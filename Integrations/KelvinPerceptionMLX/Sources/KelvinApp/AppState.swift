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

struct CandidateViewModel: Identifiable {
    let id: String
    let label: String
    let baseRecipe: Recipe
    let previewImage: NSImage
    /// The style's own recipe when `baseRecipe` is it with the shoot's carried adjustments solved in
    /// (D30, `ResultMatch`). Kept because a hero is measured against the STYLE, never against a
    /// recipe that already carries a previous hero's finish — otherwise re-applying from a matched
    /// frame would carry only what was changed since, and lose the rest.
    var unmatchedRecipe: Recipe? = nil
    /// What this look does to THIS photograph, in words, relative to Natural — `CandidateDescription`,
    /// the same sentence the iPhone shows. Empty until the set is known (it is a comparison).
    var summary: String = ""
}

// MARK: - App state (pipeline logic unchanged; presentation reimagined)

@Observable
@MainActor
final class AppState {
    var imageURL: URL?
    var fullResCI: CIImage?
    var proxyCI: CIImage?
    // Subject mask at proxy resolution (for live previews) and the measured subject brightness.
    /// Proxy-resolution subject/sky bitmaps for live previews (keyed "subject"/"sky").
    @ObservationIgnored private var proxyMaskBitmaps: [String: CIImage] = [:]
    /// The frame's measured subject/sky brightness, what produced the subject mask, and whether the
    /// subject reading is metered skin — everything the engine reads from `LocalMasks`, held as ONE
    /// value. It used to be three loose fields, and the fourth (`subjectLumaIsSkin`) was never
    /// copied across, so D20's face-lift cap reached the harness and not this app.
    @ObservationIgnored private var localMeasure: LocalMasks.Summary = .none
    var imageId: String = ""
    var perception: Perception?
    var candidates: [CandidateViewModel] = []
    var selectedCandidateId: String?
    /// The label of the candidate `OpeningRule` opened this frame in, when the measurement chose.
    /// Nil whenever the opener was the default, a shoot look, or a restored edit. D18's ruling is
    /// that a photograph may open off Natural only if the app says on screen that it chose — the
    /// line under the candidate list reads this, so setting it IS the disclosure.
    var openedInByRule: String?
    /// NOT `@Published`, deliberately. It is rebuilt on every tick of every drag, and publishing it
    /// woke the whole panel a second time per tick for something no view reads: the export and the
    /// craft-fix paths take it directly, and the only view that ever wanted anything out of it was
    /// the temperature rail, which reads the same number from `edit` (the recipe's globals ARE
    /// `edit` — see `updateActiveRecipe`).
    @ObservationIgnored var activeRecipe: Recipe?
    /// A preview image and THE PHOTO IT WAS MADE FROM. The pair is the unit here, never the image
    /// on its own.
    ///
    /// Held separately, the two drift. `imageURL` is set at the top of `loadPhoto`, before the
    /// decode has produced anything, so for the whole of a decode the app believed it was showing
    /// the new photo while every pixel on screen still belonged to the old one — and press-and-hold
    /// compared against the *previous* photograph's original. The same window opens on the cached
    /// path: `restore` swaps the original in immediately and the rendered preview only catches up
    /// when the background render lands. A failed decode left the mismatch in place permanently.
    ///
    /// Carrying the URL makes the mismatch unrepresentable rather than something each of those
    /// paths has to remember to avoid: an image belonging to another photo simply reads as nil, and
    /// the compare falls back to showing nothing rather than to showing the wrong photograph.
    struct TaggedPreview {
        let url: URL
        let image: NSImage
    }
    /// THE RENDER OUTPUT LIVES SOMEWHERE THE SLIDERS CANNOT SEE IT.
    ///
    /// These two were `@Published` on `AppState`, and every finished render therefore invalidated
    /// every view observing it — which is the entire edit panel. Measured during an automated drag:
    /// two full passes over the view tree per tick and 53 slider rows rebuilt in each, when the only
    /// thing that actually changed was a preview image and a histogram.
    ///
    /// Their own object, held by reference, so writing to it notifies the preview and the histogram
    /// and nothing else. `AppState` still owns it — this is about who is woken, not about where the
    /// state belongs.
    let preview = PreviewState()
    private var original: TaggedPreview?

    /// The current edit, rendered — nil until the first render for THIS photo has landed.
    /// The untouched original (proxy) of the photo now open, for the press-and-hold compare.
    var originalPreviewImage: NSImage? { original.flatMap { $0.url == imageURL ? $0.image : nil } }
    var showingOriginal = false
    /// Objective craft flags on the current edit (clipping, skin, cast) — empty when clean.
    var activeCraftIssues: [AestheticEvaluator.Issue] = []
    /// The measurement those flags came from, kept so a fix can be sized from what is on screen and
    /// so the UI can ask whether a fix has anywhere left to go (see `canFix`).
    private var lastCraftReading: CraftFix.Reading?
    /// Subject fixes that have been clicked and come back with nothing to give — the control is at
    /// its ceiling, or it cannot move this photo's metric at all. Cleared whenever the base changes
    /// (new photo, new candidate, reset), because then the question is open again.
    private var exhaustedFixes: Set<AestheticEvaluator.Issue> = []

    /// The full editable global adjustment set, held as ABSOLUTE values rather than deltas. Sliders bind
    /// straight to its fields; it starts from the chosen candidate and the user takes it from there.
    var edit = GlobalAdjustments.neutral
    /// The candidate's values as generated — the baseline manual edits are measured against (for
    /// the "carry my tweaks to the batch" and preference logging), and what Reset returns to.
    @ObservationIgnored private var editBaseline = GlobalAdjustments.neutral
    /// Manual straighten angle (degrees); auto-crops the corners. Per-photo framing.
    var straighten = 0.0
    /// What the camera recorded — body, lens, exposure, when and where.
    var capture = CaptureInfo()
    /// The creative look layered on the chosen candidate, if any (see `LookPreset`).
    var activeLookId: String?
    /// Per-colour HSL (the colour mixer): band → {h,s,l}. Empty bands are dropped.
    var hsl: [String: HSLAdjustment] = [:]
    var hslBand = "red"
    let hslBands = ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"]

    /// A binding to one HSL component of the currently-selected colour band.
    func hslBinding(_ kp: WritableKeyPath<HSLAdjustment, Double>) -> Binding<Double> {
        Binding(
            get: { self.hsl[self.hslBand]?[keyPath: kp] ?? 0 },
            set: { newValue in
                var a = self.hsl[self.hslBand] ?? HSLAdjustment(h: 0, s: 0, l: 0)
                a[keyPath: kp] = newValue
                if a.h == 0 && a.s == 0 && a.l == 0 { self.hsl[self.hslBand] = nil }
                else { self.hsl[self.hslBand] = a }
            })
    }
    /// Manual mask control: which auto-masks are on, and each one's strength (0…100 → opacity).
    var maskEnabled: [String: Bool] = [:]
    var maskStrength: [String: Double] = [:]
    @ObservationIgnored private var baseMasks: [Mask] = []
    /// Per-mask local adjustments the user has edited, keyed by mask id then by adjustment name.
    /// The engine proposes values (a sky mask arrives with highlights pulled down); these are the
    /// overrides on top, so an untouched mask keeps exactly what the engine chose.
    var maskAdjustments: [String: [String: Double]] = [:]
    var maskFeather: [String: Double] = [:]
    var maskTightness: [String: Double] = [:]
    var maskInvert: [String: Bool] = [:]
    var showMaskOverlay: Bool = false
    /// True while a mask's TONE slider is being dragged, which hides the overlay for the duration
    /// so the photograph is visible underneath. Set by the editors, not by the renderer.
    var isAdjustingMaskTone: Bool = false

    /// Whether the overlay is actually drawing anything — the toggle being on is not enough, since
    /// with nothing selected there is no mask to draw. The pill and the `O` key report this rather
    /// than the raw flag, so the control cannot claim to be doing something invisible.
    var isOverlayShowing: Bool { showMaskOverlay && selectedMask != nil }

    /// Presentation for every adjustment in `Mask.adjustmentKeys` — the renderer's contract, which
    /// lives in Core and is tested there. This list supplies only the label, range and unit; it
    /// must not decide WHICH adjustments exist, because that is exactly how the two mask editors
    /// drifted apart (auto masks had six, hand-drawn masks three).
    ///
    /// `assertCoversTheContract()` below checks the two agree at launch in debug builds, since the
    /// app package has no test target to check it properly.
    static let maskAdjustmentSpecs: [(key: String, label: String, range: ClosedRange<Double>, unit: String)] = [
        ("exposure_ev", "Exposure",   -3...3,      " EV"),
        // RECOVERY ONLY, and the range says so. `CIHighlightShadowAdjust`'s highlight amount is
        // documented 0…1 with 1.0 meaning "no change", so the renderer's `1.0 + highlights/100`
        // clamps for any positive value and does exactly nothing — measured at ΔE 0.0. Offering a
        // slider that is dead across half its travel is worse than offering a shorter one.
        ("highlights",  "Highlight recovery", -100...0, ""),
        ("shadows",     "Shadows",    -100...100,  ""),
        ("contrast",    "Contrast",   -100...100,  ""),
        ("saturation",  "Saturation", -100...100,  ""),
        ("vibrance",    "Vibrance",   -100...100,  "")
    ]

    /// Fails loudly in debug if the panel and the renderer disagree about which adjustments exist.
    ///
    /// The app package has no test target, so this is the only place the drift that motivated
    /// `Mask.adjustmentKeys` can be caught automatically. A missing key means a slider the
    /// renderer honours that nobody can reach; an extra one means a slider that does nothing.
    static func assertCoversTheContract() {
        assert(Set(maskAdjustmentSpecs.map(\.key)) == Set(Mask.adjustmentKeys),
               "mask panel and renderer disagree: panel has "
               + "\(Set(maskAdjustmentSpecs.map(\.key)).symmetricDifference(Set(Mask.adjustmentKeys)))"
               + " that the other does not")
    }

    /// Binding for one adjustment of one mask, falling back to the engine's own value.
    func maskAdjustmentBinding(_ maskId: String, _ key: String) -> Binding<Double> {
        Binding(
            get: {
                if let v = self.maskAdjustments[maskId]?[key] { return v }
                return self.baseMasks.first { $0.id == maskId }?.adjustments[key] ?? 0
            },
            set: { newValue in
                var all = self.maskAdjustments[maskId]
                    ?? self.baseMasks.first { $0.id == maskId }?.adjustments ?? [:]
                all[key] = newValue
                self.maskAdjustments[maskId] = all
            })
    }

    func maskFeatherBinding(_ maskId: String) -> Binding<Double> {
        Binding(get: { self.maskFeather[maskId]
                        ?? self.baseMasks.first { $0.id == maskId }?.feather ?? 0 },
                set: { self.maskFeather[maskId] = $0 })
    }

    func maskTightnessBinding(_ maskId: String) -> Binding<Double> {
        Binding(get: { self.maskTightness[maskId]
                        ?? self.baseMasks.first { $0.id == maskId }?.tightness ?? 0 },
                set: { self.maskTightness[maskId] = $0 })
    }

    func maskInvertBinding(_ maskId: String) -> Binding<Bool> {
        Binding(get: { self.maskInvert[maskId]
                        ?? self.baseMasks.first { $0.id == maskId }?.invert ?? false },
                set: { self.maskInvert[maskId] = $0 })
    }

    /// Put one mask back to exactly what the engine proposed.
    func resetMask(_ maskId: String) {
        maskAdjustments.removeValue(forKey: maskId)
        maskFeather.removeValue(forKey: maskId)
        maskTightness.removeValue(forKey: maskId)
        maskInvert.removeValue(forKey: maskId)
        onEdit()
    }
    /// Hand-added parametric gradient masks (radial / linear) — the user's own local edits.
    var userMasks: [UserMaskVM] = []

    /// Every separable subject Vision found in this photo — *this* person, *that* dog, the hillside
    /// — each with its own mask, ready to be edited on its own. Empty is a real answer (a flat
    /// landscape has no subject), not a failure.
    var subjectInstances: [SubjectInstances.Instance] = []
    /// The instance the pointer is over in the list, outlined on the canvas. A row reading
    /// "Person 2" tells you nothing about which person that is until you can see it.
    var highlightedInstanceId: String?


    /// Instances that already have a mask, so the list can show which are in play and clicking one
    /// again selects it rather than adding a duplicate.
    var maskedInstanceIds: Set<String> {
        Set(userMasks.compactMap { $0.kind == .instance ? $0.instanceId : nil })
    }

    /// Point saved per-subject masks back at the subjects in the CURRENT detection.
    ///
    /// A sidecar outlives the detection pass that made it. Reopen the photo and Vision runs again,
    /// handing out fresh per-pass indices — so a saved mask on `person1` is a mask on nothing, and
    /// the local edit the photographer saved comes back silently inert. The mask remembers where
    /// its subject *was* instead, and that survives: match the stored box against this pass by
    /// geometry and adopt whatever id it goes by now.
    ///
    /// A subject that cannot be found again keeps its old id rather than being deleted. The mask
    /// renders as nothing, but it is still in the list with its settings intact, so a detection
    /// that misses someone once does not destroy the work — reopening after it comes back finds
    /// it again.
    private func rekeyInstanceMasks() {
        let saved = userMasks.enumerated().filter { $0.element.boundInstanceId != nil }
        guard !saved.isEmpty, !subjectInstances.isEmpty else { return }
        let references = Self.instanceReferences(in: saved.map(\.element))
        guard !references.isEmpty else { return }

        let matched = SubjectInstances.reidentify(subjectInstances, as: references)
        for (index, mask) in saved {
            guard let oldId = mask.instanceId, let now = matched.instances[oldId] else { continue }
            userMasks[index].instanceId = now.id
            userMasks[index].instanceBox = now.boundingBox
            userMasks[index].instanceKind = now.kind
        }
    }

    /// Armed by "Click a subject on the photo". The next click on the canvas picks whatever is
    /// under it instead of panning.
    ///
    /// A MODE rather than an always-live click, deliberately. A bare click on the photograph
    /// already means pan-and-do-nothing, and silently turning it into "create a mask and give it a
    /// +0.3 exposure nudge" would make the canvas unpredictable — you would stop being able to
    /// click a picture just to look at it.
    var pickingInstance = false

    /// Pick the detected subject under a click on the canvas.
    ///
    /// The last mile of a feature that was otherwise already built: `SubjectInstances.detect`
    /// returns separately-masked instances, `addInstanceMask` turns one into an editable mask, and
    /// the mask list can already highlight one on the photo. The only thing missing was pointing at
    /// the thing itself, which is how anybody actually thinks about it — you look at the rock, not
    /// at a row labelled "Subject 2".
    ///
    /// **A miss is reported, not swallowed.** Vision finds salient objects, so plenty of a real
    /// photograph is not selectable: on `_DSC6390` it segments Haystack Rock exactly and returns
    /// neither of the smaller sea stacks. Handing back an empty mask there would be a control that
    /// appears to work and does nothing.
    func pickInstance(at loc: CGPoint, container: CGSize, pad: CGFloat = 24) {
        guard pickingInstance else { return }
        let rect = imageRect(in: container, pad: pad)
        guard rect.width > 0, rect.height > 0 else { return }
        let (nx, ny) = viewToNorm(loc, in: rect)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }

        guard !subjectInstances.isEmpty else {
            pickingInstance = false
            statusMessage = "Nothing separable was found in this photograph to select."
            return
        }
        guard let hit = SubjectInstances.instance(at: CGPoint(x: nx, y: ny),
                                                  in: subjectInstances) else {
            // Stay armed: a miss is usually an aim problem, and disarming would make the user
            // re-arm the tool to try the same object half an inch to the left.
            statusMessage = "Nothing detected there — \(Branding.displayName) only finds subjects that stand out. "
                + "Try the middle of the object, or use a brush mask."
            return
        }
        pickingInstance = false
        addInstanceMask(hit)
        statusMessage = "Selected \(hit.label)."
    }

    /// A click on the canvas while the heal tool is armed. `remove` is the ⌥-click path.
    ///
    /// Goes through the same `imageRect` / `viewToNorm` mapping as painting and the mask handles,
    /// so healing honours zoom, pan and straighten exactly like everything else on the canvas.
    /// The tool stays armed after a click — spot healing is a sequence of small corrections, and
    /// disarming after each one would mean re-arming for every speck.
    func healAt(_ loc: CGPoint, container: CGSize, pad: CGFloat = 24, remove: Bool = false) {
        guard healToolActive else { return }
        let rect = imageRect(in: container, pad: pad)
        guard rect.width > 0, rect.height > 0 else { return }
        let (nx, ny) = viewToNorm(loc, in: rect)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }

        if remove {
            if !removeHealSpot(near: CGPoint(x: nx, y: ny)) {
                statusMessage = "No patch there to remove"
            }
            return
        }
        healAt(CGPoint(x: nx, y: ny))
    }

    /// Whether the brush takes coverage away instead of adding it.
    ///
    /// A mode on the tool rather than a property of the mask, because it is the same brush either
    /// way — you paint, you hold the other mode, you paint back. It sits on `AppState` beside
    /// `brushRadius` for that reason, and it deliberately does NOT reset between strokes: erasing
    /// the spill off a mask takes several passes, and a mode that snapped back to Add after each
    /// one would make the second pass silently undo the first.
    var brushErases = false

    /// Which wand mask is waiting for its seed click, if any.
    ///
    /// Carries the mask's id rather than a bare flag, unlike `pickingInstance`: a wand click sets
    /// the seed of a PARTICULAR mask, and with two wands in the list a bare flag would drop the
    /// second one's seed onto the first.
    var seedingMaskId: UUID?

    /// Put a wand mask's seed where the photographer clicked.
    ///
    /// The counterpart to `pickInstance`, and the reason both exist: Vision returns the most salient
    /// thing and stops, so on `_DSC6390` it hands back Haystack Rock and neither of the smaller sea
    /// stacks. Those stacks have nothing to click — until this. Measured on that frame, the right-hand
    /// stack comes out cleanly and holds steady across a four-times range of tolerance.
    func seedWand(at loc: CGPoint, container: CGSize, pad: CGFloat = 24) {
        guard let mid = seedingMaskId,
              let idx = userMasks.firstIndex(where: { $0.id == mid }) else { return }
        let rect = imageRect(in: container, pad: pad)
        guard rect.width > 0, rect.height > 0 else { return }
        let (nx, ny) = viewToNorm(loc, in: rect)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }

        userMasks[idx].cx = nx
        userMasks[idx].cy = ny
        seedingMaskId = nil
        showMaskOverlay = true
        onEdit()
        // NAME THE RISK RATHER THAN HIDE IT. The fill is contiguous, so where the thing you clicked
        // touches something else of the same colour it will walk straight into it — measured on
        // `_DSC6390`, seeding the left sea stack leaks along the surf line into Haystack Rock at
        // every tolerance that looks reasonable. The photographer cannot know that from the slider,
        // and the coverage number cannot tell the two apart either. Only the picture can, so this
        // says where to look.
        statusMessage = "Seed set. Drag Tolerance to fit the object — if the selection jumps to "
            + "the rest of the picture, it has run into something the same colour."
    }

    // MARK: Select object — tap-to-segment (D32)

    /// Which object mask the canvas is taking taps for.
    ///
    /// Stays armed after a click, unlike the wand's `seedingMaskId`: picking an object is a short
    /// conversation — tap it, see what came back, tap the part it missed, ⌥-tap the part it took —
    /// and disarming after each tap would be the heal tool's old mistake.
    var tappingMaskId: UUID?

    /// Where Apple's segmentation model is, so the mask card can say so instead of sitting silent.
    enum ObjectSelectionState: Equatable {
        /// This Mac cannot: older than macOS 27, or a build made without its SDK.
        case unsupported
        case notPrepared, preparing, ready
        case failed(String)
    }
    var objectSelection: ObjectSelectionState =
        ObjectSegmentation.isSupported ? .notPrepared : .unsupported
    /// A selection is being segmented — the card's "Selecting…".
    var segmentingObject = false

    /// A click on the canvas while an object mask is taking taps. `exclude` is the ⌥-click path.
    /// Same `imageRect` / `viewToNorm` mapping as every other canvas tool, so zoom, pan and
    /// straighten are honoured, and taps are stored top-left like the wand's seed.
    func tapObject(at loc: CGPoint, container: CGSize, pad: CGFloat = 24, exclude: Bool = false) {
        guard let mid = tappingMaskId,
              let idx = userMasks.firstIndex(where: { $0.id == mid }) else { return }
        let rect = imageRect(in: container, pad: pad)
        guard rect.width > 0, rect.height > 0 else { return }
        let (nx, ny) = viewToNorm(loc, in: rect)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }
        if exclude && userMasks[idx].objectInclude.isEmpty {
            statusMessage = "Click the object first — ⌥-click takes a piece off a selection."
            return
        }
        let taps = exclude ? userMasks[idx].objectExclude : userMasks[idx].objectInclude
        guard taps.count < SegmentSeed.maxPoints else {
            statusMessage = "That's as many taps as a selection keeps — clear it and start again."
            return
        }
        let tap = SegmentSeed.Point(x: nx, y: ny)
        if exclude { userMasks[idx].objectExclude.append(tap) } else { userMasks[idx].objectInclude.append(tap) }
        showMaskOverlay = true
        // One tap, one undo step: two taps a moment apart are two decisions (the heal tool's rule).
        onDiscreteEdit()
    }

    /// What the object tool is waiting on, in words, for the mask card — nil when nothing is.
    /// `.unsupported` still speaks: an edit made on macOS 27 can be opened on a Mac that is not.
    var objectStatusLine: String? {
        switch objectSelection {
        case .unsupported: return "Needs macOS 27 — on this Mac the selection is empty."
        case .preparing: return "Getting Apple's object selection ready…"
        case .failed(let why): return "Object selection is unavailable — \(why)"
        case .notPrepared, .ready: return segmentingObject ? "Selecting…" : nil
        }
    }

    func clearObjectTaps(_ id: UUID) {
        guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
        userMasks[i].objectInclude = []; userMasks[i].objectExclude = []
        onDiscreteEdit()
    }

    /// Fetch and load Apple's model, once a launch. The first time on a Mac it downloads (~6 s
    /// measured) and every launch pays a model load (~10 s) that would otherwise land on the first
    /// tap — so it starts the moment the tool is picked, while the photographer is still aiming.
    ///
    /// On the Vision lane: its warm-up IS a Vision request, and the lane is what keeps this request
    /// to one at a time (see `ObjectSegmentation` for why that is the whole of D21's protection).
    func prepareObjectSelection() {
        switch objectSelection {
        case .notPrepared, .failed: break
        case .unsupported, .preparing, .ready: return
        }
        objectSelection = .preparing
        statusMessage = "Getting Apple's object selection ready — the first time, macOS downloads it…"
        Task { [weak self] in
            let failure = await Offload.run(.vision) { () -> String? in
                do { try ObjectSegmentation.prepare(); return nil } catch { return error.localizedDescription }
            }
            guard let self else { return }
            if let failure {
                self.objectSelection = .failed(failure)
                self.statusMessage = "Object selection is unavailable — \(failure)"
            } else {
                self.objectSelection = .ready
                if self.tappingMaskId != nil { self.statusMessage = "Ready — click the object." }
                self.updateActiveRecipe()
            }
        }
    }

    /// Add (or re-select) the mask for one detected subject.
    func addInstanceMask(_ instance: SubjectInstances.Instance) {
        // Kind-checked: a SKIN mask scoped to this person is a different tool, and its existence
        // must not make the pick-list refuse to create the person's lift mask.
        if let existing = userMasks.first(where: { $0.kind == .instance && $0.instanceId == instance.id }) {
            selectedUserMaskId = existing.id
            onEdit()          // selecting is not creating — do not re-arm the overlay
            return
        }
        var m = UserMaskVM(kind: .instance)
        m.instanceId = instance.id
        m.instanceLabel = instance.label
        m.instanceBox = instance.boundingBox
        m.instanceKind = instance.kind
        // A visible starting nudge, like every other mask here: a new mask that changes nothing
        // looks broken. Up for a subject (the usual reason to isolate one is that it is too dark),
        // and gentle enough to be a starting point rather than a decision.
        m.exposure = 0.3
        userMasks.append(m)
        selectedUserMaskId = m.id
        // Shown once, on CREATION only. A mask you cannot see when it appears looks broken —
        // but re-selecting an existing one used to turn the overlay back on too, which is why it
        // felt like it could not be dismissed. Turn it off and it stays off until you make
        // another mask.
        showMaskOverlay = true
        onEdit()
    }

    func adjustBrushRadius(by delta: Double) {
        brushRadius = min(0.35, max(0.02, brushRadius + delta))
    }

    func adjustHealRadius(by delta: Double) {
        healRadius = min(0.08, max(0.003, healRadius + delta))
    }

    /// Heal at a normalised point. Returns false when the click could not become a spot, so the
    /// caller can say so rather than leaving the user wondering.
    ///
    /// Sampled from the **proxy**, which is correct and is the whole point of the coordinates being
    /// normalised: the source patch is chosen from the same picture the user is looking at, and the
    /// resulting reference re-renders at export size without another search.
    @discardableResult
    func healAt(_ normalized: CGPoint) -> Bool {
        guard let proxy = proxyCI else { return false }
        guard let spot = SpotHeal.spot(in: proxy, at: normalized, radius: healRadius) else {
            statusMessage = "Nothing to heal there — that click was outside the frame"
            return false
        }
        healSpots.append(spot)
        onDiscreteEdit()
        statusMessage = healSpots.count == 1
            ? "Healed 1 spot · ⌘Z to undo"
            : "Healed \(healSpots.count) spots · ⌘Z to undo"
        return true
    }

    /// Remove the spot nearest the click, if the click is actually on one. Used by the
    /// alt-click-to-delete path.
    ///
    /// "Nearest within its own radius" rather than nearest outright, so an alt-click on empty
    /// picture removes nothing instead of silently deleting a spot somewhere else in the frame.
    @discardableResult
    func removeHealSpot(near normalized: CGPoint) -> Bool {
        var bestIndex: Int?
        var bestDistance = Double.infinity
        for (i, s) in healSpots.enumerated() {
            let dx = s.x - normalized.x, dy = s.y - normalized.y
            let d = (dx * dx + dy * dy).squareRoot()
            // Radius is a fraction of the shorter edge while dx/dy here are fractions of each axis,
            // so this is approximate. A generous 1.5× keeps a small spot clickable.
            if d <= max(s.radius * 1.5, 0.01), d < bestDistance { bestDistance = d; bestIndex = i }
        }
        guard let i = bestIndex else { return false }
        healSpots.remove(at: i)
        onDiscreteEdit()
        statusMessage = healSpots.isEmpty ? "Removed the last heal" : "Removed 1 heal"
        return true
    }

    func clearHealSpots() {
        guard !healSpots.isEmpty else { return }
        healSpots.removeAll()
        onDiscreteEdit()
        statusMessage = "Cleared every heal"
    }

    /// Spots the user has healed, in normalised coordinates — so the same list repairs the proxy
    /// preview, the full-res export, and every frame of a batch.
    ///
    /// These are placed by clicking, not detected. The detector that used to fill this array is
    /// gone; see `SpotHeal` for the measurement that killed it.
    private(set) var healSpots: [HealSpot] = []

    /// Whether the heal tool has the canvas: a click places a spot rather than doing whatever a
    /// click normally does.
    var healToolActive = false

    /// Heal size, as a fraction of the shorter edge. Small by default because this is for touch-ups
    /// — a sensor mote, a stray hair, a bit of litter on the sand — and a too-large first click is
    /// the one that makes the tool feel destructive.
    var healRadius = 0.012

    var isProcessing = false
    var statusMessage = "Drop a photo or a folder to read the light."

    private let store: PreferenceStore
    /// GPU-backed Core Image context — the "accelerator". A Metal device + cached intermediates and
    /// fast downsampling make live slider previews render on the GPU instead of the CPU.
    private let context: CIContext = {
        // Force the high-performance GPU (matters on multi-GPU Macs), cache intermediates, and skip
        // high-quality downsampling for previews. This is PREVIEW ONLY — export renders through
        // ImageWriter's own full-precision context, so output quality is never affected.
        let opts: [CIContextOption: Any] = [
            .cacheIntermediates: true, .highQualityDownsample: false, .allowLowPower: false
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: opts)
        }
        return CIContext(options: opts)
    }()
    /// Zoom (1 = fit) and pan (view points) for inspecting the photo.
    var zoom = 1.0
    var pan = CGSize.zero
    // The real on-device VLM. An actor, so the model loads once and is reused across photos.
    private let perceptionProvider = SceneReader()

    /// Used when the model can't run (not yet downloaded, offline). Low confidence keeps the
    /// engine on its conservative, measurement-only path rather than committing to a scene.
    private static let conservativeRead = Perception(
        scene: .other,
        subject: Perception.Subject(present: false, type: .none, count: .none, placement: .center),
        lighting: Perception.Lighting(condition: .indoorDaylight, direction: .diffuse, contrastRange: .normal),
        problems: [], intent: .natural, confidence: 0.3)

    /// True while a text field is taking keystrokes, so the single-key shortcuts can get out of the
    /// way — see the shortcut block in `ContentView`.
    private(set) var isEditingText = false

    init() {
        Self.assertCoversTheContract()
        let appSupport = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
            .appendingPathComponent(Branding.displayName)
        let logURL = appSupport.appendingPathComponent("preferences.jsonl")
        self.store = PreferenceStore(logFileURL: logURL)
        // After the stored properties, because it captures self.
        watchTextEditing()
    }

    /// NOTICE WHEN SOMEONE IS TYPING, because most of this app's shortcuts are single letters.
    ///
    /// `B` adds a brush mask, `Z` keeps the photo, `X` rejects it — and there are two places where
    /// letters are also just letters: renaming a mask, and naming a mask preset. A shortcut fires
    /// from anywhere in the window, so without this, typing "black rocks" into a mask name adds a
    /// brush mask, rejects the photograph and keeps the next one.
    ///
    /// The shortcuts are UNINSTALLED while a field is editing rather than made to do nothing. A
    /// shortcut that no-ops still swallows the keystroke, so the letter would simply never appear —
    /// which is a stranger bug than the one being fixed.
    ///
    /// Belt and braces on the way out: `textDidEndEditing` is the ordinary signal, but a window that
    /// loses key while a field is focused may not send it, and a flag stuck at `true` would silently
    /// kill every single-key shortcut in the app. Resigning key or active clears it too.
    private func watchTextEditing() {
        let centre = NotificationCenter.default
        func observe(_ name: Notification.Name, _ editing: Bool) {
            centre.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isEditingText = editing }
            }
        }
        // Both the control's notification and the field editor's: SwiftUI's `TextField` and the
        // hand-built `NSTextField` in the preset sheet do not go through the same one.
        observe(NSControl.textDidBeginEditingNotification, true)
        observe(NSText.didBeginEditingNotification, true)
        observe(NSControl.textDidEndEditingNotification, false)
        observe(NSText.didEndEditingNotification, false)
        observe(NSWindow.didResignKeyNotification, false)
        observe(NSApplication.didResignActiveNotification, false)
    }

    /// Screenshot/demo affordance: KELVIN_DEMO_IMAGE=<path> auto-loads a photo on launch. Inert
    /// unless the variable is set.
    func loadDemoIfRequested() async {
        guard candidates.isEmpty,
              let path = ProcessInfo.processInfo.environment["KELVIN_DEMO_IMAGE"] else { return }
        await loadPhoto(from: URL(fileURLWithPath: path))
    }

    // MARK: Folder browsing + per-photo sessions

    /// The other photos sitting in the folder you opened from, for the filmstrip, in the order the
    /// strip shows them.
    var folderPhotos: [URL] = []
    /// Photos whose edit differs from the candidate Kelvin generated (drives the strip's dot).
    var editedURLs: Set<URL> = []

    // MARK: The shoot's look

    /// The look the open shoot is in, or nil if it has never been given one. See `ShootLook` for
    /// why this is one record rather than an edit per photograph.
    ///
    /// Written by `loadShootLook`, `applyLookToShoot` and `clearShootLook`, and by tests that need a
    /// shoot already in a look; nothing else should assign it. Assigning here does NOT persist —
    /// `applyLookToShoot` is the path that writes.
    var shootLook: ShootLook?
    /// Which folder `shootLook` describes, so opening a different shoot doesn't inherit the last
    /// one's look. One folder at a time, for the same reason `captureIndex` is.
    @ObservationIgnored private var shootLookFolder: URL?
    /// Where shoot records are read and written. Always `ShootLookStore.directory` in the app; a
    /// test points it at a temporary folder so that exercising `applyLookToShoot` end to end never
    /// writes a record into the real Application Support folder.
    @ObservationIgnored var shootLookDirectory: URL = ShootLookStore.directory

    /// Point the shoot look at a folder, reading whatever was applied to it before. Cheap — one
    /// small JSON read, and only when the folder actually changes.
    func loadShootLook(for folder: URL) {
        guard shootLookFolder != folder else { return }
        shootLookFolder = folder
        shootLook = ShootLookStore.load(for: folder, in: shootLookDirectory)
    }

    /// The style a photograph should open in, before any hand-made edit is restored on top.
    ///
    /// Nil means nothing has claimed this frame and the engine's own ranking wins — which is what
    /// every photo did before shoot looks existed, and still does in a shoot nobody has applied one
    /// to. A frame with its own override beats the shoot's style; see `ShootLook.style(for:)`.
    func effectiveStyle(for photo: URL) -> String? {
        shootLook?.style(for: photo)
    }

    /// The creative look the shoot's record carries onto a photograph — Portrait film, Mono — or
    /// nil. It rides on `effectiveStyle`, never without it, and the same precedence applies: a
    /// hand-made edit restored on top replaces it entirely (`apply(_:)`). D29.
    ///
    /// Resolved through the library, so a record naming a preset a later build no longer ships
    /// carries nothing rather than something the name no longer describes.
    func effectiveLook(for photo: URL) -> LookPreset? {
        shootLook?.lookId(for: photo).flatMap(LookPreset.named)
    }

    /// The hero's measured finish the shoot carries onto a photograph (D30), or nil. Off entirely
    /// when the photographer switched the carry off — the record keeps it, so switching back on
    /// needs no re-apply.
    func effectiveIntent(for photo: URL) -> ResultMatch.Intent? {
        carryAdjustments ? shootLook?.intent(for: photo) : nil
    }

    /// Whether applying a look to the shoot also carries the finishing adjustments made by hand on
    /// the open frame — measured as what they did, and solved on each frame (D30). On by default:
    /// adjusting a frame and then pressing Apply reads as "like this", and the shoot check shows
    /// what that means on the frames least like it before anything is exported.
    var carryAdjustments = UserDefaults.standard.object(forKey: AppState.carryAdjustmentsKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(carryAdjustments, forKey: AppState.carryAdjustmentsKey)
            // Frames already put up with (or without) the carry are now showing the other answer.
            dropSessionsCarryingIntent()
        }
    }
    static let carryAdjustmentsKey = "shoot.carryAdjustments"

    /// The shoot check on screen, if one is (D31, `ShootCheckSheet`).
    var shootCheck: ShootCheckModel?
    /// Whether Apply shows the shoot check first. On by default: it is the one moment a look is
    /// about to reach frames nobody has looked at.
    var checkBeforeApply = UserDefaults.standard.object(forKey: "shoot.checkBeforeApply") as? Bool ?? true {
        didSet { UserDefaults.standard.set(checkBeforeApply, forKey: "shoot.checkBeforeApply") }
    }

    /// A hero measurement in flight, so a test (or a second apply) can wait for it.
    @ObservationIgnored private(set) var pendingIntent: Task<Void, Never>?

    /// Cached sessions of frames the shoot's carried adjustments reach, left untouched — they were
    /// put up under the previous answer and would be restored exactly as they were.
    private func dropSessionsCarryingIntent() {
        guard let shootLook else { return }
        for url in cachedSessionURLs where shootLook.style(for: url) != nil && !editedURLs.contains(url) {
            sessions.removeValue(forKey: url)
            sessionOrder.removeAll { $0 == url }
        }
    }

    /// The look the shoot carries onto the photograph whose pixels are in memory.
    ///
    /// This is part of what "untouched" MEANS on a claimed frame, which is why it is read by
    /// `selectCandidate` and `resetToCandidate` (the app putting a frame up) and by `isTouched`
    /// (the app deciding whether someone changed it). Were the carried look counted as a hand edit
    /// — `activeLookId != nil`, which is how an untouched frame used to be told apart — merely
    /// opening a frame of a Portrait-film shoot would write it an `EditStore` record on the way
    /// out, and that record would outrank the shoot's look from then on (D13, precedence #1): the
    /// next apply, or a clear, would silently stop reaching every frame anyone had looked at.
    /// Keyed on `loadedURL` for the reason `isTouched` documents — it is the frame the state is of.
    private var carriedLook: LookPreset? {
        loadedURL.flatMap(effectiveLook(for:))
    }

    /// Put the chosen look on the shoot — or on just the selected frames.
    ///
    /// **This writes one small record, not an edit per photograph.** Nothing is rendered and no file
    /// is written next to anyone's originals; the strip and the open photo simply resolve the style
    /// against each frame's own histogram from here on. Export is what makes files.
    ///
    /// An apply that covers the whole folder becomes the shoot's style and clears any override it
    /// contradicts. Anything narrower — a strip selection, or the Keep filter with nothing
    /// selected — lands as per-frame overrides and leaves the rest of the shoot alone. See
    /// `ShootLook.applying(_:to:inShootOf:)`, which is where that rule lives and is tested.
    func applyLookToShoot() {
        guard let folder = currentShootFolder else {
            statusMessage = "Open a shoot first — a look is applied to the folder you are looking at"
            return
        }
        guard let styleId = selectedCandidateId,
              let style = CandidateStyle.all.first(where: { $0.id == styleId }) else {
            statusMessage = "Pick a look first — applying it to the shoot adapts the one you have chosen"
            return
        }

        // THE WHOLE CHOICE, not half of it (D29). The creative look on the open frame goes with
        // the style: before, Soft + Portrait film applied as Soft, and every other frame came back
        // without the film look while the status line said the shoot was "in Soft" — true, and
        // not what anyone had chosen. Only the preset's id travels, never this frame's sliders.
        let lookId = activeLookId.flatMap(LookPreset.named)?.id
        let choice = ShootLook.choiceLabel(style: style.label, look: lookId)

        // Read BEFORE the record changes. "Untouched" is measured against what the shoot carries
        // (see `carriedLook`), so asked after the assignment below it would compare the frame on
        // screen with the look it is ABOUT to get — and a frame showing the old record's Portrait
        // film, untouched, would read as hand-edited and be left standing in the old look.
        let openWasUntouched = !isTouched
        // What the open frame is showing of a PREVIOUS hero's finish, read before the record changes
        // for the same reason. Re-applying from a frame that shows carried adjustments, untouched,
        // carries them on — what you see is what you apply.
        let intentOnOpen = loadedURL.flatMap { effectiveIntent(for: $0) }

        let scope = applyScope()
        let coversWholeShoot = ShootLook.covers(scope, folderPhotos)
        var look = (shootLook ?? ShootLook())
            .applying(styleId, look: lookId, to: scope, inShootOf: folderPhotos)
        look.appliedAt = ISO8601DateFormatter().string(from: Date())
        ShootLookStore.save(look, for: folder, in: shootLookDirectory)
        shootLook = look
        shootLookFolder = folder

        // The photo on screen was composed against the OLD look and would otherwise sit there
        // contradicting the strip until you navigated away and back. Only when it is in scope, and
        // never over an edit somebody made by hand — that is the one thing a shoot look never wins
        // against, and silently discarding it here would be the worst version of this feature.
        //
        // Keyed on `loadedURL`, not `imageURL`: `candidates` and `isTouched` describe the frame
        // whose pixels are actually in memory, and mid-decode those are two different photographs.
        if let open = loadedURL, scope.contains(open), openWasUntouched {
            // `selectCandidate` puts the new record's creative look up with the style, so both
            // branches arrive at candidate + look — the fallback included (see `loadPhoto`).
            if candidates.contains(where: { $0.id == styleId }) {
                selectCandidate(id: styleId)
            } else if let first = candidates.first {
                // The curator dropped this style for THIS frame. Fall back to the engine's own
                // first choice — the answer reopening the photo would give — rather than leaving
                // the previous look standing, which is neither what was asked for nor what the
                // export will write.
                selectCandidate(id: first.id)
            }
        }

        // EVERY OTHER FRAME IN SCOPE THAT IS SITTING IN THE SESSION CACHE HAS TO GO.
        //
        // `openPhoto` returns early on a cached session and never reaches `loadPhoto`, which is the
        // only place the shoot look picks a candidate. So a frame browsed BEFORE this apply would
        // be restored exactly as it was — canvas showing the old look, export writing the new one,
        // and no way to tell from the strip which you were going to get.
        //
        // Hand-edited frames keep their session: a hand edit outranks the look, so nothing about
        // them changed, and dropping one would spend a decode to arrive at the same picture.
        let stale = staleSessionURLs(coveredBy: scope, cached: cachedSessionURLs)
        for url in stale {
            sessions.removeValue(forKey: url)
            sessionOrder.removeAll { $0 == url }
        }

        // Says which of the three scopes actually happened, because they are three different
        // promises. "This shoot is in Vivid" over a kept-only apply is a lie the record no longer
        // tells and the status line must not either.
        let n = scope.count, s = scope.count == 1 ? "" : "s"
        let base: String
        if coversWholeShoot {
            base = "This shoot is in \(choice) — \(n) photo\(s), each adapted to its own frame"
        } else if selectedPhotos.isEmpty {
            base = "\(n) kept photo\(s) set to \(choice) — rejected and undecided frames are "
                + "unchanged"
        } else {
            base = "\(n) selected frame\(s) set to \(choice) — the rest of the shoot is unchanged"
        }
        let settled = base + ". Export edited writes the files"
        statusMessage = settled

        // Start reading the frames nobody has opened yet. Applying a look is the moment someone
        // commits to the shoot, and it is the last moment before export at which six seconds a
        // frame can be spent without anybody waiting on it.
        //
        // The count arrives with the seed rather than before it: the unread filter runs off the
        // main actor, so reading `shootReadTotal` on the next line quoted whatever the last
        // neighborhood seed had left there — usually 0, occasionally 16 out of a 400-frame shoot.
        // Only rewrite the line if it is still the one this apply wrote; a seed landing after the
        // user has done something else must not talk over what that something else said.
        readShootAhead { [weak self] unread in
            guard let self, unread > 0, self.statusMessage == settled else { return }
            self.statusMessage = base + " · reading \(unread) of them now, so export doesn't have to"
        }

        carryHeroFinish(openWasUntouched: openWasUntouched, intentOnOpen: intentOnOpen,
                        styleId: styleId, lookId: lookId, scope: scope, folder: folder,
                        appliedAt: look.appliedAt, base: base)
    }

    /// The hero's finish, measured and attached to the record an apply just wrote (D30).
    ///
    /// After the record, not before it: measuring renders the hero twice, and the apply itself must
    /// not wait on that — the strip and the status line answer at once, and the carried adjustments
    /// land a moment later. Guarded on `appliedAt`, so a measurement that finishes after a newer
    /// apply or a clear writes nothing.
    private func carryHeroFinish(openWasUntouched: Bool, intentOnOpen: ResultMatch.Intent?,
                                 styleId: String, lookId: String?, scope: [URL], folder: URL,
                                 appliedAt: String?, base: String) {
        guard carryAdjustments else { return }
        let heroName = loadedURL?.lastPathComponent
        if openWasUntouched {
            // Nothing new was done here by hand; carry on whatever this frame was already showing.
            guard let intentOnOpen, let current = shootLook else { return }
            let next = current.attaching(intentOnOpen, source: current.intentSource ?? heroName,
                                         to: scope, inShootOf: folderPhotos)
            ShootLookStore.save(next, for: folder, in: shootLookDirectory)
            shootLook = next
            return
        }
        guard let job = heroFinishJob(styleId: styleId, lookId: lookId) else { return }
        pendingIntent = Task { [weak self] in
            let measured = await Self.measure(job)
            guard let self, self.shootLookFolder == folder, let current = self.shootLook,
                  current.appliedAt == appliedAt,
                  let intent = measured, !intent.isNeutral else { return }
            let next = current.attaching(intent, source: heroName, to: scope, inShootOf: self.folderPhotos)
            ShootLookStore.save(next, for: folder, in: self.shootLookDirectory)
            self.shootLook = next
            // Frames browsed since the apply were put up without the carry; like the apply's own
            // sweep, they have to be read again to show it.
            self.dropSessionsCarryingIntent()
            if self.statusMessage.hasPrefix(base) {
                self.statusMessage = base + " · your adjustments on \(heroName ?? "this frame") go "
                    + "with it, matched on each frame. Export edited writes the files"
            }
        }
    }

    /// What measuring the open frame's hand finish needs, or nil when there is nothing to measure.
    ///
    /// Measured against what the app PUT UP — the style (unmatched), with the creative look the
    /// apply carries — and with geometry and healing left out of both, because a straightened crop
    /// changes what every region measures without being a finishing move.
    func heroFinishJob(styleId: String, lookId: String?) -> IntentJob? {
        guard isTouched, let candidate = candidates.first(where: { $0.id == styleId }),
              let finished = activeRecipe, let proxy = proxyCI else { return nil }
        var baseline = candidate.unmatchedRecipe ?? candidate.baseRecipe
        if let look = lookId.flatMap(LookPreset.named) { baseline = look.applied(to: baseline) }
        baseline.geometry = nil; baseline.heal = nil
        var done = finished
        done.geometry = nil; done.heal = nil
        return IntentJob(proxy: proxy, baseline: baseline, finished: done, masks: canvasMaskBitmaps)
    }

    /// Render the hero twice on the render lane and measure the difference.
    static func measure(_ job: IntentJob) async -> ResultMatch.Intent? {
        await Offload.run(.render, qos: .userInitiated) {
            IntentResult(value: ResultMatch.intent(proxy: job.proxy, baseline: job.baseline,
                                                   finished: job.finished, maskBitmaps: job.masks))
        }.value
    }

    /// The hero measurement's inputs, crossing to the render lane. Core Image images are immutable
    /// recipes for pixels; the box says the crossing is deliberate, as `RenderInput` does.
    struct IntentJob: @unchecked Sendable {
        let proxy: CIImage
        let baseline: Recipe
        let finished: Recipe
        let masks: [String: CIImage]
    }
    private struct IntentResult: Sendable { let value: ResultMatch.Intent? }
    /// A frame's opening candidate crossing to the render lane to have the carried finish solved in.
    private struct MatchJob: @unchecked Sendable {
        let proxy: CIImage
        let masks: [String: CIImage]
        let style: Recipe
    }
    private struct MatchResult: @unchecked Sendable {
        let recipe: Recipe
        let preview: CGImage?
    }

    /// The frames `applyLookToShoot` will claim: the selection if there is one, otherwise the whole
    /// shoot narrowed by the Keep flag when asked. Pure, so the rule is testable without a window.
    func applyScope() -> [URL] {
        guard selectedPhotos.isEmpty else {
            return folderPhotos.filter { selectedPhotos.contains($0) }
        }
        return batchTargets(keepersOnly: batchKeepersOnly)
    }

    // MARK: Reading the shoot ahead of time

    /// How far the background read has got. Zero total means nothing is running.
    private(set) var shootReadDone = 0
    private(set) var shootReadTotal = 0

    /// ONE queue, one loop, one progress surface. Both background-read callers feed the same
    /// engine: `applyLookToShoot` seeds the full scope (`readShootAhead`), browsing seeds the
    /// sixteen nearest unread frames (`seedNeighborhoodRead`). The policy — ordering, dedupe,
    /// the energy bound, what a stop suppresses — lives in `ReadAheadQueue`, where it is tested.
    @ObservationIgnored private var readQueue = ReadAheadQueue()
    /// The single loop draining `readQueue`. Started by `ensureReadLoop`, ended by teardown or
    /// by the queue running dry.
    @ObservationIgnored private var readLoopTask: Task<Void, Never>?
    /// The background read currently ON THE MODEL, held separately from the loop so the
    /// foreground can cancel the generation without killing the loop — the provider checks
    /// cancellation mid-generation, the loop catches it and re-enqueues the frame. See the
    /// perceive site in `loadPhoto`.
    @ObservationIgnored private var backgroundReadTask: Task<Perception, Error>?
    /// The neighborhood being computed off the main actor, so a seed for a photo the user has
    /// already left never lands.
    @ObservationIgnored private var seedTask: Task<Void, Never>?
    /// The whole-shoot sweep's own seed, held apart from the neighborhood's.
    ///
    /// They shared one slot, and the mode guard that was supposed to keep browsing from outranking
    /// a sweep is blind to a sweep whose scope filter is still running. So pressing Apply and then
    /// touching the strip — which is exactly what someone does next, since the whole point is that
    /// the read happens while they carry on culling — cancelled the sweep outright, and nothing
    /// ever re-seeded it. Export then paid the perception cost per frame, with someone waiting.
    @ObservationIgnored private var sweepSeedTask: Task<Void, Never>?

    var isReadingShoot: Bool { shootReadTotal > 0 && shootReadDone < shootReadTotal }
    /// Whether the current read is the whole-shoot sweep (Apply) rather than the browsing
    /// neighborhood — the toolbar words them differently, because "Reading 5/16" over a
    /// 110-frame folder made the owner ask what the 16 was.
    var isSweepingShoot: Bool { readQueue.mode == .sweep }

    /// Read every frame the look covers that has not been read yet, in the background.
    ///
    /// **This is the difference between a two-minute export and a forty-five-minute one.** Measured
    /// over 25 frames at 24 MP, perception is 96% of what exporting a look-carried frame costs, and
    /// export used to pay it per frame, at the moment someone was waiting for files. Doing it here
    /// moves the same seconds to the moment they have just told the app what they want and are about
    /// to go on culling — and `PerceptionStore` means it is paid once, ever, per photograph.
    ///
    /// It yields to the photograph on screen. The provider is an actor with one read in flight, so a
    /// background read that queued ahead of the frame someone just clicked would make browsing feel
    /// broken — which is a worse bug than the slow export this fixes.
    /// - Parameter announce: called on the main actor once the sweep is actually seeded, with the
    ///   number of frames it will read. The count cannot be read back synchronously — the scope
    ///   filter is a `stat` and a JSON decode per frame and runs off the main actor — so the caller
    ///   that wants to say "reading 400 of them now" has to be told, rather than ask.
    func readShootAhead(announce: (@MainActor @Sendable (Int) -> Void)? = nil) {
        sweepSeedTask?.cancel()
        let modelId = perceptionProvider.activeModelID
        let scope = applyScope()
        sweepSeedTask = Task { [weak self] in
            // The unread filter is a `stat` and a JSON decode per frame OF THE WHOLE SCOPE, at
            // the moment Apply was clicked — off the main actor, like the neighborhood seed and
            // every other per-file pass in this file. Same pattern, previously applied to one
            // seeder and not the other.
            let targets = await Offload.run(.io) {
                scope.filter { PerceptionStore.load(for: $0, modelId: modelId) == nil }
            }
            guard let self, !Task.isCancelled else { return }
            self.readQueue.seedSweep(targets)
            self.publishReadProgress()
            self.ensureReadLoop()
            announce?(self.shootReadTotal)
        }
    }

    /// Read the frames AROUND the photo on screen while nobody is waiting — so arrowing on to the
    /// next frame meets a scene that is already read instead of a six-second wait.
    ///
    /// Seeded automatically: at the end of every `loadPhoto`, when a cached session is restored,
    /// and again when the capture index lands and re-sorts the strip (the neighbors change with
    /// the order). Deliberately bounded to `ReadAheadQueue.neighborhoodSize` frames and re-seeded
    /// as the anchor moves — the automatic queue never grows beyond the neighborhood. The
    /// whole-shoot sweep stays where it is: on the Apply button, where the intent is explicit.
    func seedNeighborhoodRead() {
        // A sweep outranks browsing, and a halt means the user said stop; `seedNeighborhood`
        // refuses both, but checking here too saves computing a neighborhood only to drop it.
        guard readQueue.mode == .idle || readQueue.mode == .neighborhood else { return }
        guard let anchor = imageURL, folderPhotos.count > 1 else { return }
        let folder = folderPhotos
        let modelId = perceptionProvider.activeModelID
        seedTask?.cancel()
        seedTask = Task { [weak self] in
            // The unread filter is a `stat` and a JSON read per neighbor, and the walk visits
            // more than it keeps once nearby frames are read — off the main actor, like every
            // other per-file pass in this file.
            let picks = await Offload.run(.io, qos: .utility) {
                ReadAheadQueue.neighborhood(around: anchor, in: folder) {
                    PerceptionStore.load(for: $0, modelId: modelId) == nil
                }
            }
            guard let self, !Task.isCancelled, self.imageURL == anchor else { return }
            self.readQueue.seedNeighborhood(picks)
            self.publishReadProgress()
            self.ensureReadLoop()
        }
    }

    private func publishReadProgress() {
        shootReadTotal = readQueue.total
        shootReadDone = readQueue.done
    }

    private func ensureReadLoop() {
        guard readLoopTask == nil, readQueue.hasWork else { return }
        readLoopTask = Task { [weak self] in
            await self?.runReadLoop()
            guard !Task.isCancelled, let self else { return }
            self.readLoopTask = nil
            self.publishReadProgress()
            // A seed can land between the loop running dry and this line — it saw a live
            // `readLoopTask` and declined to start another. Nobody else will, so check.
            self.ensureReadLoop()
        }
    }

    /// The one loop that drains `readQueue`, whoever seeded it.
    ///
    /// Per frame: decode + proxy (detached, background priority), then the model. The NEXT
    /// frame's decode starts while this frame is on the model — decode is 0.3–1.2 s of a 5–6.5 s
    /// frame and used to run strictly after the previous inference in every path. At most ONE
    /// decode runs ahead, because a decode transiently holds a full 60 MP frame (~100+ MB);
    /// only the materialised 768 px proxy outlives it (see `decodeReadProxy`).
    private func runReadLoop() async {
        // The frame after the in-flight one, decoding while the model works.
        var decodeAhead: (url: URL, task: Task<ReadAheadProxy, Error>)?
        // The proxy of a frame whose read the foreground preempted — kept (it is a small 768 px
        // bitmap, not the decode) so the retry skips straight to the model.
        var preempted: (url: URL, proxy: CIImage)?
        while !Task.isCancelled {
            // Yield to the photograph on screen, to export and to share — between frames, on the
            // same 200 ms poll the sweep has always used. Mid-frame preemption is the
            // foreground's move, via `backgroundReadTask`.
            while ReadAheadQueue.mustYield(isProcessing: isProcessing,
                                           isPreparingShare: isPreparingShare), !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if Task.isCancelled { break }
            guard let url = readQueue.next() else { break }
            // Re-check the store at CLAIM time, not just at seed time: during a sweep the
            // foreground may have read and saved this exact frame (a sweep is never re-seeded),
            // and a six-second generation for an answer already on disk is the one duplicate an
            // audit found this loop could still spend.
            // On the I/O lane: `load` stats the original twice, and on a sleeping network share
            // that is the main thread beachballing between two frames of a read-ahead.
            let claimModel = perceptionProvider.activeModelID
            if await Offload.run(.io, { PerceptionStore.load(for: url, modelId: claimModel) }) != nil {
                readQueue.markDone()
                publishReadProgress()
                continue
            }
            publishReadProgress()
            let modelId = perceptionProvider.activeModelID
            do {
                let proxy: CIImage
                if let held = preempted, held.url == url {
                    proxy = held.proxy
                } else if let ahead = decodeAhead, ahead.url == url {
                    decodeAhead = nil
                    proxy = try await ahead.task.value.proxy
                } else {
                    proxy = try await Self.decodeReadProxy(url).value.proxy
                }
                preempted = nil
                // A decode warmed for a frame the queue no longer has next — a re-seed moved the
                // neighborhood — is money already spent; drop it rather than read the wrong frame.
                if let ahead = decodeAhead, ahead.url != readQueue.upcoming {
                    ahead.task.cancel()
                    decodeAhead = nil
                }
                // PIPELINE: start the next frame's decode now, while this frame is on the model.
                if decodeAhead == nil, let upcoming = readQueue.upcoming {
                    decodeAhead = (upcoming, Self.decodeReadProxy(upcoming))
                }
                if Task.isCancelled { break }
                // The read itself, in its own task so the FOREGROUND can cancel it without
                // cancelling this loop. The provider checks cancellation mid-generation.
                let job = Task { [perceptionProvider] in
                    try await perceptionProvider.perceive(proxy)
                }
                backgroundReadTask = job
                do {
                    let read = try await job.value
                    backgroundReadTask = nil
                    // Saved only on a COMPLETED read. The provider re-checks cancellation after
                    // the generation returns — a cancelled stream finishes NORMALLY with partial
                    // text rather than throwing — so a preempted read leaves `job` as
                    // `CancellationError`, never as a parseable-looking partial.
                    PerceptionStore.save(read, for: url, modelId: modelId)
                    readingNotes[url] = .some(read.notes)
                    readQueue.markDone()
                } catch {
                    backgroundReadTask = nil
                    // Preemption arrives two ways and BOTH must requeue, not skip: as
                    // `CancellationError` (the provider's post-generation check), or — if any
                    // future path swallows that — as whatever error a half-generated read
                    // produced while `job` stood cancelled. The job's own flag is the truth;
                    // an audit found the error-type test alone silently dropping preempted
                    // frames from a sweep, each one a six-second cost at export time.
                    if error is CancellationError || job.isCancelled {
                        // The whole read-ahead being torn down (stop button, shoot change)
                        // cancels THIS loop too — go; the queue was cleared by the teardown.
                        if Task.isCancelled { break }
                        // The foreground took the model back mid-generation. Put the frame
                        // back at the head — nothing was saved — and wait out the load at the
                        // top of the loop; the retry reuses the proxy held above.
                        preempted = (url, proxy)
                        readQueue.requeue()
                    } else {
                        // The model genuinely failed on this frame. Same rule as a failed
                        // decode below: swallowed, counted, and the sweep moves on.
                        readQueue.markDone()
                    }
                }
            } catch {
                // A frame that will not decode is not a failure of the sweep — export reports
                // it by name when it gets there. Counted done, so progress keeps moving —
                // whatever the decode threw, the claim must be resolved or the loop would
                // leave a frame dangling in the count.
                readQueue.markDone()
            }
            publishReadProgress()
        }
        decodeAhead?.task.cancel()
    }

    /// A materialised 768 px perception proxy, boxed to cross the actor boundary on the same
    /// promise `DecodedForExport` makes: read-only `CIImage`, safe for concurrent reads.
    private struct ReadAheadProxy: @unchecked Sendable {
        let proxy: CIImage
    }

    /// Decode one frame and hand back ONLY its perception proxy. The full-resolution decode
    /// lives and dies inside the `autoreleasepool` — the read-ahead never holds a 60 MP frame
    /// beyond the downsample, which is what makes running one decode ahead affordable.
    ///
    /// On the decode lane at LOW priority, behind anything the foreground asks for: the photograph
    /// on screen must never queue behind one nobody is looking at yet. `.utility` rather than
    /// `.background` QoS, because the lane is serial and a background-throttled decode at its head
    /// would hold up a foreground decode queued behind it — the old priority inversion in new
    /// clothes. The lane and its own context are what keep this decode from ever holding a lock
    /// the preview or the candidate build is waiting on; see `Offload`.
    private nonisolated static func decodeReadProxy(_ url: URL) -> Task<ReadAheadProxy, Error> {
        Task {
            try await Offload.run(.decode, qos: .utility, priority: .low) {
                // An evicted neighbour is left in iCloud, not read. Its first byte is a 40-second
                // download, and this lane's one slot would be held for all of it while the photo
                // actually opened queued behind — measured at 50 s, then 5 minutes. The frame is
                // read when someone opens it; the read loop counts it done like any undecodable
                // one. See `CloudFile`.
                if CloudFile.isEvicted(url) { throw CloudFile.DownloadFailed(name: url.lastPathComponent) }
                return try autoreleasepool {
                    let image = try ImageDecoder.decode(url: url)
                    return ReadAheadProxy(
                        proxy: Self.materialiseDecoded(PerceptionProxy.downsample(image)))
                }
            }
        }
    }

    /// The toolbar's stop button. It means STOP: the queue empties and automatic seeding stays
    /// suppressed until the shoot changes or the user explicitly applies a look — otherwise the
    /// next arrow key would quietly restart the thing they just turned off.
    func stopReadingShoot() {
        tearDownReadAhead(halting: true)
    }

    /// Leaving the shoot ends the read-ahead with it, but the NEXT folder starts clean.
    func resetReadAhead() {
        tearDownReadAhead(halting: false)
    }

    /// Everything that has to stop before `exit()` may run: the read-ahead, the in-flight read,
    /// the scans. Synchronous — see `DocumentOpenDelegate.applicationShouldTerminate` for why it
    /// must not live inside a Task. `awaitQuiescenceForQuit` is the wait that follows.
    func cancelForQuit() {
        // The last slider move may still be waiting out its coalescing delay, and nothing after
        // this point will land it. Save what is on screen before anything is torn down.
        if !perPhotoStateIsCleared, let url = loadedURL { persistEdit(for: url) }
        tearDownReadAhead(halting: true)
        perceiveTask?.cancel(); perceiveTask = nil
        scanTask?.cancel()
        captureIndexTask?.cancel()
        hashTask?.cancel()
        // The batch export too. Its loop checks for cancellation between frames, and a frame
        // mid-write finishes through `ImageWriter`'s rename-into-place, so nothing half-written
        // ever sits under a real name. Without this the export kept decoding and perceiving
        // through the grace period, and a quit that sampled the lanes between two of its frames
        // could read as clean and `exit()` under the next generation.
        exportTask?.cancel()
    }

    /// Wait — briefly — for the model and the GPU lanes to let go. Returns whether they did; the
    /// caller leaves through `_exit` when they did not, because `exit()` under a thread that is
    /// still inside MLX or mid-command-buffer in Core Image aborts in Metal (the crash reports of
    /// 21 August 2026).
    ///
    /// A GENERATION is waited for — a cancelled one ends within a token or two. A model load is
    /// not: it cannot be interrupted, and two seconds of nothing before a quit is the wrong way
    /// to spend them. `isBusy` still reports it, so the caller takes the `_exit` route.
    func awaitQuiescenceForQuit() async -> Bool {
        //
        // AND IF ANYTHING WAS BUSY WHEN QUIT WAS ASKED FOR, THE ANSWER IS "NOT CLEAN" EVEN AFTER THE
        // WAIT. `isGenerating` drops when `perceive` returns — but a cancelled generation returns
        // while mlx-swift-lm's own token task is still finishing the step it was on, and an
        // `exit()` in that window ran the destructors under it and crashed (caught by the drag
        // harness on 21 August 2026, after three hand tests had passed on timing). There is no
        // way to see that inner task from here, so: busy at the moment of asking means the process
        // leaves through `_exit`, which skips the destructors. Nothing is lost — edits are on
        // disk as they are made — and the wait still lets a render or an export finish its file.
        // EVERY lane, not only the three that obviously render: the vision lane measures masks
        // through Core Image, the scan lane decodes RAWs for the focus check, and thumbnails are
        // renders too. Any of them mid-command-buffer at `exit()` is the same Metal abort.
        func gpuBusy() -> Bool {
            Offload.Lane.allCases.reduce(0) { $0 + Offload.depth(of: $1) } > 0
        }
        // An export in flight counts as busy even if the lanes happen to be empty at this
        // instant — it is between frames, and its next one starts a generation or a render a
        // moment later. `_exit` is the deliberate route; the files already written are whole.
        let wasBusy = perceptionProvider.isBusy || gpuBusy() || isExporting
        let deadline = Date().addingTimeInterval(2)
        while gpuBusy() || perceptionProvider.isGenerating, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return !wasBusy && !perceptionProvider.isBusy && !gpuBusy()
    }

    private func tearDownReadAhead(halting: Bool) {
        seedTask?.cancel(); seedTask = nil
        // Both seeders, or a sweep seeded a moment before the user pressed stop would land after
        // the teardown and start the loop again.
        sweepSeedTask?.cancel(); sweepSeedTask = nil
        // The in-flight generation dies mid-token — the provider checks — and never saves.
        backgroundReadTask?.cancel(); backgroundReadTask = nil
        readLoopTask?.cancel(); readLoopTask = nil
        if halting { readQueue.halt() } else { readQueue.reset() }
        publishReadProgress()
    }

    /// Take the look back off the shoot. One record removed, rather than a sweep through a folder
    /// deleting four hundred edits — which is the whole reason the record exists.
    ///
    /// Hand-made edits are deliberately left alone: they were never part of the look, and this is a
    /// button someone presses to undo an experiment, not to lose an afternoon's work.
    func clearShootLook() {
        guard let folder = currentShootFolder, let old = shootLook else { return }
        // Before the record goes, for the reason `applyLookToShoot` reads it first: "untouched"
        // is measured against what the shoot carries, and once it carries nothing a frame still
        // showing its Portrait film would count as hand-edited — and be SAVED as one.
        let openWasUntouched = !isTouched
        let openCarriedALook = carriedLook != nil
        ShootLookStore.remove(for: folder, in: shootLookDirectory)
        shootLook = nil

        // The creative look comes off with the record (D29) — on the frame on screen, if it was
        // only there because the shoot put it there. The style is left standing, as it always
        // was: nothing is lost by it, and reopening the frame gives the engine's own ranking.
        if openWasUntouched, openCarriedALook, let id = selectedCandidateId {
            selectCandidate(id: id)
        }
        // And from every cached frame that was carrying one. A cached session is restored exactly
        // as it was stashed, look included, and with the record gone that look would read as a
        // hand edit on the way back out and be written to disk as one — a cleared look that
        // resurrects itself frame by frame as the shoot is browsed. Frames the old record gave
        // only a style keep their sessions: restoring them costs nothing and saves nothing.
        let carried = folderPhotos.filter { old.lookId(for: $0) != nil }
        for url in staleSessionURLs(coveredBy: carried, cached: cachedSessionURLs) {
            sessions.removeValue(forKey: url)
            sessionOrder.removeAll { $0 == url }
        }
        statusMessage = "Look removed from this shoot — hand-made edits are untouched"
    }

    /// The folder the open shoot lives in. Nil when nothing is open.
    var currentShootFolder: URL? {
        imageURL?.deletingLastPathComponent() ?? folderPhotos.first?.deletingLastPathComponent()
    }

    /// What the apply control says it will do. It names the scope because the same button means two
    /// different things depending on whether anything is selected, and a control that does not say
    /// which is how someone restyles four hundred frames meaning to restyle four.
    var applyButtonLabel: String {
        let scope = applyScope()
        if !selectedPhotos.isEmpty { return "Apply to \(selectedPhotos.count) selected" }
        // "Apply to shoot" over a Kept-only scope names a folder and touches a fraction of it.
        if !ShootLook.covers(scope, folderPhotos) { return "Apply to \(scope.count) kept" }
        return "Apply to shoot"
    }

    var applyButtonHelp: String {
        // The whole choice, named the way the apply will record it: "Soft + Portrait film" when a
        // creative look is on, so the tooltip cannot promise less than the shoot will get (D29).
        let style = selectedCandidateId.flatMap { id in
            CandidateStyle.all.first { $0.id == id }
        }.map { ShootLook.choiceLabel(style: $0.label, look: activeLookId) } ?? "the chosen look"
        let scope = applyScope()
        let n = scope.count, s = n == 1 ? "" : "s"
        let adapted = " Each frame is read and corrected on its own — the style is adapted, never "
            + "copied. Nothing is written until you export."
        if !selectedPhotos.isEmpty {
            return "Put \(style) on just the \(n) selected frame\(s). The rest of the shoot keeps "
                + "the look it has."
        }
        if !ShootLook.covers(scope, folderPhotos) {
            return "Put \(style) on just the \(n) frame\(s) flagged Keep. Rejected and undecided "
                + "frames keep the look they have."
        }
        return "Put \(style) on all \(n) photo\(s) in this shoot." + adapted
    }

    // MARK: Strip selection
    //
    // Selection exists so a look can land on SOME of the shoot. It is deliberately separate from
    // `imageURL` — the frame you are looking at and the frames you are acting on are different
    // questions, and conflating them means you cannot see one photograph while changing another.

    /// The frames picked out in the strip. Empty means "the whole shoot", which is what every
    /// action here defaults to.
    var selectedPhotos: Set<URL> = []
    /// The anchor a shift-click extends from — the last frame clicked without shift.
    @ObservationIgnored private var selectionAnchor: URL?

    /// A click in the strip, with whatever modifiers were held.
    ///
    /// Plain click opens the photograph and drops the selection, because that is what clicking a
    /// thumbnail has always done and a selection nobody can see themselves leaving is a trap.
    /// Command adds or removes one frame; shift extends from the anchor.
    ///
    /// **Extending walks `visiblePhotos`, not `folderPhotos`** — what is on screen, in the order it
    /// is on screen. Walking the full folder instead would sweep up frames the filter is hiding:
    /// shift-click across a strip filtered to keepers and you would silently select the rejects
    /// sitting between them, then apply a look to photographs you had already thrown out.
    func stripClick(_ url: URL, extend: Bool, toggle: Bool) {
        if toggle {
            if selectedPhotos.contains(url) { selectedPhotos.remove(url) }
            else { selectedPhotos.insert(url); selectionAnchor = url }
            return
        }
        let strip = visiblePhotos
        if extend, let anchor = selectionAnchor,
           let a = strip.firstIndex(of: anchor), let b = strip.firstIndex(of: url) {
            selectedPhotos = Set(strip[min(a, b)...max(a, b)])
            return
        }
        selectedPhotos = []
        selectionAnchor = url
        Task { await openPhoto(url) }
    }

    /// Everything the strip is showing — again not the whole folder, for the same reason. "Select
    /// all" over frames you cannot see is how a filter becomes a trap.
    func selectAllPhotos() {
        let strip = visiblePhotos
        selectedPhotos = Set(strip)
        selectionAnchor = strip.first
    }

    func clearSelection() {
        selectedPhotos = []
        selectionAnchor = nil
    }

    // MARK: Strip order
    //
    // The strip sorted by filename, which is only a proxy for the order the frames were taken in:
    // two bodies, two cards, a renamed export or a frame counter past 9999 all interleave wrongly
    // and there was no way to say so. The rules live in `PhotoOrder` (KelvinCore) so they are
    // testable without a window; what lives here is when to re-sort and where the dates come from.

    /// Time, because "the shoot in order" means time. Not persisted: which order a folder wants is
    /// a property of the folder — a wedding wants time, a folder of numbered scans wants names —
    /// so carrying last week's choice into an unrelated shoot would be a worse guess than the
    /// default is.
    var photoSort: PhotoSortKey = .captureTime { didSet { reorderFolderPhotos() } }
    var photoSortReversed = false { didSet { reorderFolderPhotos() } }

    /// When and where each photo in `captureIndexFolder` was taken. Empty until the background read
    /// lands, which `PhotoOrder.sorted` treats as "nothing is dated" — so the strip shows filename
    /// order in the meantime rather than an empty or jumping list.
    ///
    /// One index rather than a dates dictionary, because grouping by place needs the positions and
    /// they come out of the SAME header read. Reading the folder twice to get them separately would
    /// double the slowest part of opening a shoot.
    /// Written by `loadCaptureIndex` and by tests that need a folder with known dates and positions;
    /// nothing else should assign it.
    var captureIndex = PhotoOrder.CaptureIndex()
    /// Which directory `captureIndex` describes. One folder at a time, which is how a shoot is
    /// worked: opening every frame of a 437-shot folder must not re-read 437 EXIF headers each
    /// time. Leaving for another folder and coming back costs one re-read, which is the price of
    /// not carrying an unbounded cache of dates for folders nobody is looking at.
    @ObservationIgnored private var captureIndexFolder: URL?
    @ObservationIgnored private var captureIndexTask: Task<Void, Never>?
    /// True while the read is in flight, so the strip's sort control can say the order is not
    /// settled yet instead of appearing to have sorted wrongly.
    private(set) var captureInfoPending = false

    /// Whether the order on screen is still provisional. Only true under capture-time sort — the
    /// read also runs when you are sorting by name (so switching later is instant), but a name
    /// sort is not waiting on it and must not display as though it were.
    var sortOrderPending: Bool { captureInfoPending && photoSort == .captureTime }

    /// Put `folderPhotos` back in the order the controls currently ask for. Cheap — a sort of a
    /// few hundred URLs against an in-memory dictionary, no file access.
    private func reorderFolderPhotos() {
        folderPhotos = PhotoOrder.sorted(folderPhotos, by: photoSort,
                                         reversed: photoSortReversed, captureDates: captureIndex.dates)
    }

    /// The per-file work a filmstrip needs — capture times, which photos carry edits, which are
    /// flagged — run only when the strip is actually on screen.
    ///
    /// Deferred rather than dropped: the strip still shows everything the moment you open it. What
    /// changed is that opening a single photograph no longer pays for a shoot you did not ask to
    /// see. Called again when the strip is unfolded, and idempotent, so the cost lands once.
    func loadFolderDetailIfVisible(for folder: URL, photos: [URL]) {
        guard UserDefaults.standard.bool(forKey: FilmstripFold.expandedKey) else {
            pendingFolderDetail = (folder, photos)
            return
        }
        pendingFolderDetail = nil
        loadCaptureIndex(for: folder, photos: photos)
        loadEditedMarkers(among: photos)
        // In memory already — `FlagStore` keeps the whole map and this is a dictionary lookup per
        // frame, no filesystem at all. Stays synchronous.
        flags = FlagStore.flags(among: photos)
    }

    /// Which frames carry a saved edit, for the strip's dots.
    ///
    /// One `stat` per frame, in Application Support rather than on the user's volume — so this is
    /// never the slow one, even over a share. Off the main actor anyway: 437 stats is 437 stats, and
    /// this class has twice put the window on the floor by doing per-file work on the main thread.
    private func loadEditedMarkers(among photos: [URL]) {
        Task { [weak self] in
            let edited = await Offload.run(.io, qos: .utility) {
                EditStore.edited(among: photos)
            }
            self?.editedURLs.formUnion(edited)
        }
    }

    /// The folder whose detail has not been read yet, held so unfolding the strip can pay the cost
    /// then instead of on open.
    @ObservationIgnored private var pendingFolderDetail: (folder: URL, photos: [URL])?

    /// Called when the strip is unfolded. Pays the deferred cost, once.
    func filmstripDidExpand() {
        guard let pending = pendingFolderDetail else { return }
        pendingFolderDetail = nil
        loadCaptureIndex(for: pending.folder, photos: pending.photos)
        loadEditedMarkers(among: pending.photos)
        flags = FlagStore.flags(among: pending.photos)
    }

    /// Read when and where each frame was taken, **off the main thread**, and re-sort when it lands.
    ///
    /// An EXIF read is a header read, not a decode, so it is cheap per file — but 437 files is 437
    /// file opens, and this codebase has twice put the window on the floor by doing per-file work
    /// on the main thread (thumbnails once decoded whole RAWs during view layout and the window
    /// never appeared). So: never on the main thread, never blocking the open, and the strip is
    /// usable in filename order throughout.
    private func loadCaptureIndex(for folder: URL, photos: [URL]) {
        guard captureIndexFolder != folder else { return }      // already have this folder
        captureIndexTask?.cancel()
        captureIndexFolder = folder
        captureIndex = PhotoOrder.CaptureIndex()
        captureInfoPending = true
        // The one place that knows the shoot has changed, so it is where everything keyed to the
        // OLD shoot is let go of.
        //
        // The scan is the expensive one: the fast path reads a RAW's embedded preview and serves
        // repeat visits from `MediaCache`, but a first pass over bodies that embed no usable
        // preview is still a full decode per frame — and an abandoned scan used to carry on
        // regardless and hold the progress flag that stops the next folder's scan
        // from ever starting. The dictionaries are cheap each but unbounded across a session — the
        // thumbnail cache is ~68 KB a frame, so five shoots is ~150 MB of 160 px previews for
        // folders nobody has open, and it was never cleared anywhere.
        scanTask?.cancel()
        scanEpoch += 1        // the cancelled scan's epilogue must not touch the next folder's state
        focusScanProgress = nil
        focusScanETA = nil
        let keep = Set(photos)
        thumbnails = thumbnails.filter { keep.contains($0.key) }
        focus = focus.filter { keep.contains($0.key) }
        triage = triage.filter { keep.contains($0.key) }
        captureIndexTask = Task { [weak self] in
            let index = await Offload.run(.io, qos: .utility) {
                // Through the cache rather than `PhotoOrder.captureIndex` directly. The ordering
                // rules stay in `PhotoOrder` where they are tested; the difference is only that a
                // folder opened yesterday does not re-read 437 EXIF headers to draw the same strip.
                // Locally that saves a second; over SMB it is the dominant cost of opening a shoot.
                MediaCache.shared.captureIndex(for: photos)
            }
            guard !Task.isCancelled, let self else { return }
            // Guard against a folder switch that started while this read was running — a late
            // result must not re-sort the strip you are looking at now using another folder's
            // dates.
            guard self.captureIndexFolder == folder else { return }
            self.captureIndex = index
            self.captureInfoPending = false
            self.reorderFolderPhotos()
            // The strip may just have re-sorted into capture order, which changes who the open
            // photo's NEIGHBORS are — re-seed the read-ahead around the same anchor in the new
            // order. This is also the folder-open seed: on open, the index landing is the moment
            // the shoot's real order is known.
            self.seedNeighborhoodRead()
            // A folder with no positions in it cannot be grouped by place, and leaving the lens
            // selected would partition the shoot into one group called "No location" — which looks
            // like the grouping is broken rather than like the files have no GPS. The menu says why
            // the choice is unavailable; the strip goes back to flat.
            if self.stripGrouping == .place, !index.hasAnyLocation {
                self.stripGrouping = .none
            }
            // A NEW SHOOT NEEDS ITS OWN MEASUREMENTS, and the filter cannot ask for them because it
            // did not change. `stripFilter`'s `didSet` starts the scan when you SELECT `Best`, but
            // selecting a folder is the other half of the same question: this method has just
            // dropped the previous shoot's `triage`, so a filter that was filtering a moment ago is
            // now reading an empty dictionary and showing everything. Nothing would ever have
            // started a scan for the new folder — the identical defect the filter's `didSet` fixes,
            // reached through the other door.
            //
            // Here rather than at the top of `loadCaptureIndex` because `scanFocus` measures
            // `folderPhotos`, and this is the point at which that is known to be the new shoot —
            // `reorderFolderPhotos` above has just sorted it.
            if self.stripFilter.needsScan { self.scanFocus() }
            // Ask for the place names now the positions are known. One lookup per distinct rounded
            // coordinate, so a shoot in one valley costs a single request rather than four hundred —
            // and nothing happens at all when the setting is off.
            PlaceNames.shared.resolveAll(Array(index.locations.values))
        }
    }

    // MARK: Culling — deciding what stays, before editing what's left
    //
    // A folder is often two hundred frames and the workspace showed all of them, which is the
    // thing that makes a shoot feel unmanageable. The established answer is to decide first and
    // edit second: one binary decision per frame, driven from the keyboard, then hide everything
    // you rejected. Ratings and colour labels are deliberately absent — dozens of possible states
    // per photo is what makes culling slow.

    /// Keep/reject per photo, loaded for the current folder.
    var flags: [URL: PhotoFlag] = [:]

    /// Which frames the strip is showing.
    enum StripFilter: String, CaseIterable {
        case all = "All", keepers = "Keepers", undecided = "Undecided"
        case edited = "Edited", soft = "Focus", flagged = "Flagged"
        case best = "Best"

        /// Whether this filter can only be answered by the triage scan.
        ///
        /// `Keepers`, `Undecided` and `Edited` read decisions the photographer made by hand, so they
        /// are correct the instant a folder opens. These three read MEASUREMENTS: `Best` needs the
        /// near-duplicate fingerprints, `Focus` the acuity reading, `Flagged` the concerns. On an
        /// unmeasured folder none of them has anything to filter on.
        var needsScan: Bool {
            switch self {
            case .best, .soft, .flagged: return true
            case .all, .keepers, .undecided, .edited: return false
            }
        }
    }
    var stripFilter: StripFilter = .all {
        didSet {
            // ASKING FOR THE ANSWER IS ASKING FOR THE MEASUREMENT — the same rule `stripGrouping`
            // already applies to the `Similar` lens, and the reasoning recorded there applies here
            // word for word: a control that appears to do nothing on any folder nobody happens to
            // have scanned yet is indistinguishable from a broken control.
            //
            // `Best` was shipped without it and was reported as broken within the hour, twice. It
            // was not broken. On a folder with no fingerprints every frame is its own run of one,
            // every frame is the sharpest of its run, and the filter honestly returns the whole
            // shoot — and nothing anywhere was ever going to start the scan that would change that
            // answer, because only the `Similar` lens started one. Waiting did not help, which is
            // why it looked broken both before AND after "a scan" that had never actually run.
            //
            // Measured on the owner's 437-frame shoot: 148 groups, 109 of them holding more than
            // one frame. `Best` has two thirds of that shoot to hide and could not see any of it.
            //
            // Idempotent — `scanFocus` guards on a scan already running and returns immediately
            // once every frame in the folder has a verdict.
            if stripFilter.needsScan { scanFocus() }
        }
    }

    /// Photos the strip should actually display, after the filter. The frame you are editing is
    /// always included — filtering the open photo out from under yourself is disorienting.
    var visiblePhotos: [URL] {
        // Hoisted, and ONLY for the filter that needs it. `sharpestOfSimilarRuns` sorts and
        // re-groups the whole folder; evaluating it inside the closure would do that once per
        // photograph, which on a 438-frame shoot is the same shape as the bug that made the strip
        // nine tenths of the cost of a slider drag before `LazyHStack` (see `grid`).
        let best = stripFilter == .best ? sharpestOfSimilarRuns : []
        return folderPhotos.filter { url in
            if url == imageURL { return true }
            switch stripFilter {
            case .all:       return flags[url] != .reject
            case .keepers:   return flags[url] == .keep
            case .undecided: return flags[url] == nil
            // What you have actually worked on. The strip has drawn a dot for this since the
            // filmstrip existed; it just could not be filtered on, which is the half that makes it
            // useful — "show me the twenty I edited" is the last step of a shoot.
            case .edited:    return editedURLs.contains(url)
            // Review, not a verdict: this is the list to LOOK at, so the false positives are
            // the point of it rather than something hidden by it.
            case .soft:      return focus[url]?.isSoft == true
            // EVERYTHING THE SCAN NOTICED, which `Focus` deliberately is not. The scan reports four
            // concerns and only the two about sharpness could be filtered on — a frame flagged
            // `veryDark` or `veryBright` drew a badge on its thumbnail and then could not be
            // gathered up, so the one action those flags exist to enable (look at them together,
            // decide, move on) meant scrolling the whole shoot hunting for triangles.
            case .flagged:   return isFlaggedByScan(url)
            // ONE FRAME PER GROUP OF ALIKE — the sharpest of each. This is the marker on the
            // thumbnail (`sharpestInRun`, the scope icon) turned into something you can act on:
            // the mark answered "which of these six" and then left you scrolling past the other
            // five anyway.
            case .best:      return best.contains(url)
            }
        }
    }

    /// The sharpest frame of every near-duplicate run in the folder, plus every frame the scan has
    /// not fingerprinted yet.
    ///
    /// **Computed from `folderPhotos`, not `visiblePhotos`, and that is structural rather than a
    /// preference**: `visiblePhotos` consumes this to answer `.best`, so deriving it from the
    /// filtered list would recurse. It also happens to be the right answer — which frames are alike
    /// is a fact about the shoot, not about what the strip is currently showing.
    ///
    /// Unfingerprinted frames are INCLUDED. "No signature yet" is not the same claim as "this is a
    /// duplicate", and the cost of the two mistakes is not symmetric: showing a frame that later
    /// turns out to be a near-duplicate wastes a glance, while hiding one because the scan has not
    /// reached it yet loses a photograph from the view with nothing to tell you it happened. The set
    /// tightens on its own as the scan lands.
    ///
    /// A run of one contributes its single frame, so this reads as "the shoot with the duplicates
    /// collapsed" rather than "only frames that carry the marker" — the latter would empty the strip
    /// for any shoot without bursts in it, which is most of them.
    /// `Best` is selected and there is nothing for it to work from.
    ///
    /// Which frames are alike comes from the scan's fingerprints. With none, every frame is its own
    /// run of one, every frame is the sharpest of its run, and the filter returns the whole shoot —
    /// honest, useless, and indistinguishable from a filter that does not work. It shipped that way
    /// and was reported within the hour as "the best filtering of the sharpest not working", which
    /// is exactly right.
    ///
    /// The fix is a notice rather than a different rule. Including unfingerprinted frames is still
    /// correct *during* a scan — a half-measured shoot should not hide the half it has not reached —
    /// so the rule stays and the empty case explains itself.
    var bestFilterNeedsScan: Bool { bestFilterNote != nil }

    /// Why `Best` is showing more than it should, or nil when it is showing exactly what it means.
    ///
    /// Two states produce the same useless-looking result and they need different sentences:
    ///
    ///   • **Nothing scanned.** Every frame is its own run of one, so `Best` returns the shoot.
    ///   • **Partly scanned.** Unmeasured frames are deliberately included, so `Best` returns the
    ///     measured picks PLUS everything the scan has not reached — which on a 126-frame shoot
    ///     a few seconds in is essentially the whole thing. This is the state that made the fix
    ///     for the first one look like it had not worked, because the answer barely changes until
    ///     the scan finishes.
    ///
    /// Saying the count is the point. "Best needs the scan" on a shoot that is 90% measured is a
    /// lie; "112 of 126 still to measure" tells you to wait, and "14 still to measure" tells you
    /// the answer you are looking at is nearly right.
    var bestFilterNote: String? {
        guard stripFilter == .best else { return nil }
        let pending = folderPhotos.filter { triage[$0] == nil }.count
        guard pending > 0 else { return nil }
        if pending == folderPhotos.count {
            return "Nothing measured yet — Best needs the scan to know which frames are alike."
        }
        return "\(pending) of \(folderPhotos.count) still to measure — "
            + "Best shows unmeasured frames until the scan reaches them."
    }

    var sharpestOfSimilarRuns: Set<URL> {
        let chronological = PhotoOrder.sorted(folderPhotos, by: .captureTime,
                                              captureDates: captureIndex.dates)
        let frames = chronological.compactMap { url -> PhotoTriage.Frame? in
            guard let signature = triage[url]?.signature else { return nil }
            return PhotoTriage.Frame(url: url, signature: signature, captured: captureIndex.dates[url])
        }
        var picks = Set(chronological.filter { triage[$0] == nil })
        for run in PhotoTriage.groups(frames) {
            if let best = sharpestFrame(in: run) { picks.insert(best) }
        }
        return picks
    }

    /// A frame's focus reading from wherever it exists.
    ///
    /// There are two sources and they are not redundant: `focus` is filled for the photograph being
    /// opened (which may never have been scanned), and the shoot scan fills it from each verdict —
    /// but the verdict is the durable record and `focus` is a cache of one field of it. Reading
    /// through both means a sharpness question can never be answered "unmeasured" for a frame the
    /// scan has plainly measured, which is the shape of bug that comes from two dictionaries that
    /// are supposed to agree.
    func focusReading(_ url: URL) -> FocusMeasure.Reading? {
        focus[url] ?? triage[url]?.focus
    }

    /// The sharpest of a run, or its first frame when nothing in it could be measured.
    ///
    /// Ties go to the EARLIER frame: two frames of one pose can measure identically to the last
    /// decimal, and `max(by:)` would otherwise pick whichever the array order happens to put last —
    /// so the mark, and now the filter, would move about between renders for no reason the
    /// photographer can see.
    private func sharpestFrame(in urls: [URL]) -> URL? {
        let measured = urls.compactMap { url -> (URL, Double)? in
            guard let reading = focusReading(url), reading.measurable else { return nil }
            return (url, reading.acuity)
        }
        guard let best = measured.max(by: { $0.1 < $1.1 }) else { return urls.first }
        return measured.first(where: { $0.1 == best.1 })?.0 ?? best.0
    }

    // MARK: Grouping — how the strip is partitioned
    //
    // ONE control, ONE axis. Two passes in Core partition a shoot and they are complementary rather
    // than competing: `PhotoOrder.grouped` by when and where (day / burst / place, from one EXIF
    // header read), `PhotoTriage.groups` by what the picture looks like (a 64-bit difference hash
    // plus a time signal, from the triage scan).
    //
    // Surfacing both as separate menus would be worse than either. "How is the strip organised" is
    // ONE question, and a photographer who has picked "by day" and then meets a second, orthogonal
    // grouping control has to hold two partitions in their head to predict what they will see. So
    // similarity is a PEER of the metadata lenses — None / Burst / Day / Place / Similar — and not a
    // second dimension over them. See docs/DECISIONS.md, D-browse-1, including why the nested
    // version was rejected despite being strictly more expressive.

    /// The lens the strip is read through.
    enum StripGrouping: String, CaseIterable, Hashable {
        case none, burst, day, place, similar

        /// Short, for the control's own label.
        var label: String {
            switch self {
            case .none:    return "None"
            case .burst:   return "Burst"
            case .day:     return "Day"
            case .place:   return "Place"
            case .similar: return "Similar"
            }
        }

        /// Spelled out, for the menu — where there is room to say what the lens actually does.
        var longLabel: String {
            switch self {
            case .none:    return "No grouping"
            case .burst:   return "Bursts"
            case .day:     return "Capture day"
            case .place:   return "Place"
            case .similar: return "Similar pictures"
            }
        }

        /// The Core lens, where there is one. `nil` for the two cases Core does not own: no grouping
        /// at all, and similarity — which comes from the triage scan rather than the EXIF index.
        var coreKey: PhotoOrder.PhotoGroupKey? {
            switch self {
            case .burst:   return .burst
            case .day:     return .day
            case .place:   return .location
            case .none, .similar: return nil
            }
        }
    }

    var stripGrouping: StripGrouping = .none {
        didSet {
            // Similarity needs fingerprints, and the fingerprints come out of the scan the "Check
            // focus" button already runs — one pass, one 1200 px proxy per frame, both readings.
            // So asking for the lens IS asking for the measurement. The alternative is a menu item
            // that appears to do nothing on any folder nobody happens to have scanned yet, which is
            // indistinguishable from a broken control. Idempotent, and a no-op once the folder is
            // measured.
            if stripGrouping == .similar { scanFocus() }
        }
    }

    /// Whether grouping by place can say anything. False for most folders — a camera without GPS
    /// records no position at all — and false while the header read is still in flight, when the
    /// honest answer is "not yet" rather than "everything is in one place".
    var canGroupByPlace: Bool { captureIndex.hasAnyLocation }

    /// A run of the strip drawn under one heading.
    struct StripGroup: Identifiable, Equatable {
        let id: String
        /// `nil` draws no heading. A lone frame is not a burst and not a cluster of alike pictures,
        /// and heading every singleton would bury the runs that ARE one under a row of labels. Day
        /// and Place always have one: a day with a single frame in it is still that day.
        let heading: String?
        /// The second line — a count, a time span, a position. Never load-bearing on its own.
        let detail: String?
        let urls: [URL]
    }

    /// `visiblePhotos`, partitioned by the current lens.
    ///
    /// `nil` under `.none`, deliberately: a flat strip is a different rendering, not a grouping with
    /// one bucket — the same reason `PhotoGroupKey` carries no `.none` case. Modelling it as one
    /// bucket would make the view unwrap a heading it must not draw.
    var stripGroups: [StripGroup]? {
        guard stripGrouping != .none else { return nil }
        let photos = visiblePhotos
        guard !photos.isEmpty else { return [] }

        if stripGrouping == .similar { return similarGroups(photos) }
        guard let key = stripGrouping.coreKey else { return nil }
        // Groups and their members arrive in FINAL order — residue last, the strip's reverse already
        // applied. Do not re-sort them here.
        return PhotoOrder.grouped(photos, by: key, index: captureIndex,
                                  reversed: photoSortReversed)
            .map { group in
                StripGroup(id: group.id,
                           heading: heading(for: group),
                           detail: detail(for: group),
                           urls: group.urls)
            }
    }

    /// Near-duplicates, from the fingerprints the scan produced.
    ///
    /// Unmeasured frames are a residue group at the end rather than singletons scattered through the
    /// strip, because "no fingerprint yet" is not the same claim as "this picture is unique" and the
    /// two must not read alike. The group empties itself as the scan lands.
    private func similarGroups(_ photos: [URL]) -> [StripGroup] {
        // In CAPTURE order, not strip order: `PhotoTriage.groups` is order-dependent by construction
        // — a different order seeds different groups — and it documents capture order as its
        // contract, because that makes the seed the first frame of a burst and it is what the time
        // half of its rule assumes. Reversing the strip must change the order runs are SHOWN in,
        // never which frames are in a run together.
        let chronological = PhotoOrder.sorted(photos, by: .captureTime, captureDates: captureIndex.dates)
        let frames = chronological.compactMap { url -> PhotoTriage.Frame? in
            guard let signature = triage[url]?.signature else { return nil }
            return PhotoTriage.Frame(url: url, signature: signature, captured: captureIndex.dates[url])
        }
        let unmeasured = chronological.filter { triage[$0] == nil }

        var groups = PhotoTriage.groups(frames).map { urls in
            StripGroup(id: "similar:\(urls.first?.path ?? "")",
                       heading: urls.count > 1 ? "\(urls.count) alike" : nil,
                       detail: nil,
                       urls: urls)
        }
        if photoSortReversed { groups.reverse() }
        if !unmeasured.isEmpty {
            groups.append(StripGroup(id: "similar:unmeasured",
                                     heading: "Not measured yet",
                                     detail: "\(unmeasured.count) \(unmeasured.count == 1 ? "frame" : "frames")",
                                     urls: unmeasured))
        }
        return groups
    }

    /// Headings are the app's to format — Core does no localisation on purpose.
    private func heading(for group: PhotoOrder.PhotoGroup) -> String? {
        if group.isResidue {
            switch group.kind {
            case .day, .burst: return "No date"
            case .location:    return "No location"
            }
        }
        switch group.kind {
        case .day:
            guard let start = group.start else { return nil }
            return DateFormatter.localizedString(from: start, dateStyle: .full, timeStyle: .none)
        case .burst:
            // A run of one is not a burst. Saying so for every unrepeated frame in a shoot would be
            // several hundred headings, and the runs worth seeing would be lost among them.
            guard group.count > 1, let start = group.start else { return nil }
            return Self.timeOfDay.string(from: start)
        case .location:
            guard let anchor = group.anchor else { return nil }
            // A place name when one is known, degrees otherwise.
            //
            // This used to read "Coordinates, not a place name. Reverse geocoding is a network call,
            // and this app does not make network calls." That was reversed deliberately (D14): the
            // promise Kelvin makes is that your PHOTOGRAPHS are processed here rather than uploaded
            // to be processed, and a rounded coordinate exchanged for a town name is not that. It is
            // a switch in Settings, on by default, and `PlaceNames` is inert when it is off.
            //
            // Degrees remain the fallback and always will: the lookup is asynchronous, it can fail,
            // and a heading that goes blank waiting for the network would be worse than one that
            // reads in degrees. One decimal place is about 11 km — enough to tell two venues apart
            // without pretending to a precision the heading is not for.
            if let name = PlaceNames.shared.cachedName(for: anchor) { return name }
            return Self.coordinates(anchor)
        }
    }

    private func detail(for group: PhotoOrder.PhotoGroup) -> String? {
        let frames = "\(group.count) \(group.count == 1 ? "frame" : "frames")"
        guard !group.isResidue else { return frames }
        switch group.kind {
        case .day, .location:
            return frames
        case .burst:
            guard group.count > 1 else { return nil }
            // The span, so a six-frame run over two seconds reads differently from one over a
            // minute. Whole seconds: EXIF records the shutter to the second, so a decimal here
            // would be inventing resolution the file does not have.
            guard let duration = group.duration, duration >= 1 else { return frames }
            return "\(frames) · \(Int(duration.rounded()))s"
        }
    }

    /// Shared, because a `DateFormatter` is expensive to build and these are formatted per heading
    /// during view layout.
    private static let timeOfDay: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    /// "50.4°N, 4.1°W" — hemisphere letters rather than signs, which is how a position is read.
    static func coordinates(_ point: GeoPoint) -> String {
        let lat = String(format: "%.1f°%@", abs(point.latitude), point.latitude >= 0 ? "N" : "S")
        let lon = String(format: "%.1f°%@", abs(point.longitude), point.longitude >= 0 ? "E" : "W")
        return "\(lat), \(lon)"
    }

    // MARK: Focus review
    //
    // Soft frames are SURFACED, never acted on. The measurement is good but not infallible, and an
    // automatic reject would quietly bin a frame you would have kept while hiding the evidence
    // that it got it wrong. Flagging for review keeps a false positive visible and one keystroke
    // from being corrected — which is also the only way the thresholds ever get better.

    /// Acuity per photo, filled in by the scan. Absent = not yet measured, which is distinct from
    /// measured-and-fine and is why this is not a Set.
    var focus: [URL: FocusMeasure.Reading] = [:]
    var focusScanProgress: Double?      // nil = not scanning
    /// The scan's time remaining, already phrased ("about 2 minutes left"). nil until the pace
    /// is measurable, and always nil when `focusScanProgress` is. See `ProgressETA`.
    var focusScanETA: String?

    /// What a scan concluded about each frame, beyond sharpness.
    ///
    /// Read in the SAME pass as focus rather than a second one. Both want the same 1200 px proxy,
    /// and that proxy is the dominant cost of the pass — an embedded-preview read on the fast
    /// path, a full RAW decode on the fallback. Scanning twice would pay it twice for a
    /// measurement that adds 2 ms.
    ///
    /// Deliberately NOT wired to any filter that hides frames. The concerns are advisory: the rule
    /// from the culling work is that photos are flagged for review, never auto-rejected, "so you
    /// can discover false positives" — and the pass that produces these deleted four of its own
    /// seven proposed verdicts after they fired on perfectly good photographs.
    ///
    /// This was declared, published, and never written to: the scan called a focus-only helper, so
    /// every verdict Core had been taught to produce was discarded before it reached the window.
    /// Nothing read the dictionary either, so it cost nothing and did nothing — the same shape as
    /// the dead `onFlag` the audit found, and it is why the near-duplicate grouping had no
    /// fingerprints to group on.
    var triage: [URL: PhotoTriage.Verdict] = [:]

    var softCount: Int { folderPhotos.filter { focus[$0]?.isSoft == true }.count }

    // MARK: What a photograph is, in words, for VoiceOver
    //
    // The app had no accessibility labels at all — every thumbnail and the canvas itself announced
    // as an unlabelled image — while generating an accurate one-sentence description of every
    // photograph and showing it only to people who can see it. A photo editor will never be fully
    // usable without sight, but "Backlit portrait against a bright window, subject in shadow" is a
    // great deal better than "image", and the text already exists and is now cached per photo.

    /// One frame, spoken. Filename first because that is its identity, then the reading, then the
    /// decisions someone has already made about it.
    ///
    /// Order matters: VoiceOver users hear this while arrowing through a shoot, so the thing that
    /// distinguishes one frame from the next has to come before the things most frames share.
    func spokenDescription(for url: URL) -> String {
        var parts = [url.lastPathComponent]
        if let note = cachedReading(for: url), !note.isEmpty {
            parts.append(note)
        }
        switch flags[url] {
        case .keep:   parts.append("flagged Keep")
        case .reject: parts.append("flagged Reject")
        case nil:     break
        }
        if editedURLs.contains(url) { parts.append("edited") }
        // The scan's findings, in the words it already uses for the tooltip — an automatic judgement
        // that is visible to sighted users and silent to everyone else is half a feature.
        if let verdict = triage[url], !verdict.concerns.isEmpty {
            parts.append(verdict.concerns.map(\.message).joined(separator: ", "))
        }
        return parts.joined(separator: ". ")
    }

    /// The model's sentence for a frame, from memory or from the cache on disk — without decoding
    /// anything. Nil for a frame nobody has read yet, which is the honest answer rather than a
    /// guess.
    func cachedReading(for url: URL) -> String? {
        if url == imageURL, let note = perception?.notes { return note }
        // IN MEMORY, NOT ON DISK. This is read by every filmstrip cell's accessibility label on every
        // evaluation of the strip — and the strip evaluates often. `PerceptionStore.load` is a file
        // open and a JSON decode; a profile of a slider drag found 11% of main-thread time here,
        // reading the same 437 sentences again and again. Misses are remembered too (`.some(nil)`),
        // or an unread shoot would stat every frame every pass until the model caught up.
        if let known = readingNotes[url] { return known }
        // A miss is filled from disk on the I/O lane, never here: this runs inside a view's body,
        // and the load stats the original — a network round trip per strip cell on a share. The
        // cell says nothing for one evaluation and the sentence arrives with the next.
        guard !readingNotesPending.contains(url) else { return nil }
        readingNotesPending.insert(url)
        let modelId = perceptionProvider.activeModelID
        Task { [weak self] in
            let note = await Offload.run(.io, qos: .utility) {
                PerceptionStore.load(for: url, modelId: modelId)?.notes
            }
            guard let self else { return }
            self.readingNotesPending.remove(url)
            if self.readingNotes[url] == nil { self.readingNotes[url] = .some(note) }
        }
        return nil
    }
    @ObservationIgnored private var readingNotesPending: Set<URL> = []

    /// `cachedReading`'s memo. Filled on first ask and whenever a read lands (`rememberPerception`,
    /// the read-ahead loop), so a frame's sentence appears in the strip as soon as it exists.
    @ObservationIgnored private var readingNotes: [URL: String?] = [:]

    /// Did the scan notice anything at all about this frame — sharpness or exposure.
    ///
    /// Deliberately a union rather than "has an exposure concern": someone reviewing what the scan
    /// found wants all of it in one pass, and a filter that silently omitted the soft frames would
    /// be the more surprising of the two possible wrong answers.
    func isFlaggedByScan(_ url: URL) -> Bool {
        if focus[url]?.isSoft == true { return true }
        return triage[url]?.concerns.isEmpty == false
    }

    /// How many frames the scan flagged, for the filter chip's count.
    var flaggedCount: Int { folderPhotos.filter { isFlaggedByScan($0) }.count }

    /// What else the scan noticed about a frame, beyond sharpness: a frame so dark or so bright that
    /// most of it carries no detail. Focus concerns are excluded because the soft badge and the Focus
    /// filter already say that, and saying it twice in two glyphs on one thumbnail is noise.
    ///
    /// These fire on almost nothing by design — every threshold sits past the most extreme frame in
    /// 836 of the owner's real photographs — so a badge here means something unusual, which is
    /// exactly what makes it worth drawing.
    func exposureConcerns(for url: URL) -> [PhotoTriage.Concern] {
        (triage[url]?.concerns ?? []).filter { $0 != .softFocus && $0 != .outOfFocus }
    }

    /// The scan's findings for one frame, in words, for the strip's tooltip. The measurement travels
    /// with the flag on purpose: an automatic judgement you cannot see the number behind is one you
    /// can neither trust nor argue with.
    func scanNote(for url: URL) -> String? {
        guard let verdict = triage[url] else { return nil }
        var parts: [String] = []
        if verdict.focus.measurable {
            parts.append(String(format: "acuity %.1f", verdict.focus.acuity))
        }
        parts.append(contentsOf: verdict.concerns.map(\.message))
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The sharpest frame of each run the strip is currently showing, where the run has more than one
    /// frame in it.
    ///
    /// This is the whole point of paying for the scan. Culling a burst is one question — "which of
    /// these six is the one" — and sharpness is the part of that question a machine can answer, on a
    /// measurement already taken. It stays a MARKER: nothing is flagged, hidden or rejected on the
    /// strength of it, because the sharpest frame of a run is not always the keeper (the one where
    /// the subject's eyes are open usually beats it) and a pass that decided for you would be wrong
    /// in exactly the cases you care most about.
    ///
    /// Only under Burst and Similar. Under Day or Place a "sharpest" is the sharpest frame of a whole
    /// afternoon, which answers no question anyone was asking.
    var sharpestInRun: Set<URL> {
        guard stripGrouping == .burst || stripGrouping == .similar,
              let groups = stripGroups else { return [] }
        var picks: Set<URL> = []
        for group in groups where group.urls.count > 1 {
            // At least two of the run must have been measurable, or "sharpest" is a claim about one
            // reading and a shrug. Shared tie-break with the `Best` filter — see `sharpestFrame` —
            // so the frame the marker points at is always the frame the filter keeps.
            let measurable = group.urls.filter { focusReading($0)?.measurable == true }
            guard measurable.count > 1, let best = sharpestFrame(in: group.urls) else { continue }
            picks.insert(best)
        }
        return picks
    }

    /// The scan, held so leaving the folder can stop it. See `scanFocus` for why that matters.
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// Which scan is CURRENT. A cancelled scan's task group can take seconds to drain its
    /// in-flight decodes, and its trailing flush and epilogue run after that — by which time the
    /// next folder's scan may own the dictionaries and the progress flag. Bumped on every start
    /// and every external cancel; a task whose captured epoch no longer matches publishes nothing.
    @ObservationIgnored private var scanEpoch = 0

    /// Measure every frame in the folder, newest results published as they arrive so the strip
    /// fills in progressively rather than freezing until the end.
    func scanFocus() {
        guard focusScanProgress == nil else { return }      // already running
        let photos = folderPhotos
        guard !photos.isEmpty else { return }
        focusScanProgress = 0

        // Only the ones not already read — the scan used to walk every frame in the folder and skip
        // them one at a time, which made the progress bar lie about how much work was left.
        //
        // Keyed on the VERDICT, not on `focus`. Opening a photograph measures its focus as part of
        // the edit path, and that path produces no fingerprint — so skipping frames that merely have
        // a focus reading would leave whichever frames you had opened with no signature, and the
        // near-duplicate grouping silently missing exactly the pictures you had been working on.
        let pending = photos.filter { triage[$0] == nil }
        guard !pending.isEmpty else { focusScanProgress = nil; return }

        // HELD AND CANCELLABLE, because this pass can still be minutes long and it was neither.
        //
        // The costs have fallen twice since that bit: the fast path now reads a RAW's embedded
        // preview instead of paying ~1170 ms of full decode per frame (8½ minutes across a
        // 437-frame folder, which is where these rules were learned), and a verdict measured once
        // is now served from `MediaCache` on every later visit for the price of a `stat`. What
        // remains slow is the cold fallback — a body that embeds no usable preview still pays the
        // full decode — so the rules stay. Nothing stored the task and nothing cancelled it, so
        // leaving for another folder left all of it running — four cores decoding frames nobody is
        // looking at, each in-flight task holding a 1200 px proxy. Worse, `focusScanProgress` is
        // the re-entry guard, so the new folder's scan (and the Similar lens, which asks for one)
        // silently did nothing until the abandoned one drained.
        scanTask?.cancel()
        scanEpoch += 1
        let epoch = scanEpoch
        scanTask = Task { [weak self] in
            var done = 0
            // Fed per COMPLETION, below, not per flush — the batching of publishes is a SwiftUI
            // economy and must not become the clock the rate is measured with.
            var eta = ProgressETA()
            // SEVERAL AT ONCE. This was one photo at a time, and on a folder of large frames that
            // is minutes: the cost is dominated by decoding, and decoding one file leaves nine
            // cores idle.
            //
            // Safe to parallelise where the measurement passes on a single photo were not:
            // `FocusMeasure` is a Laplacian and a gradient, with no Vision anywhere in it. Vision
            // is the framework that crashes when two of its requests race, and none of this
            // touches it.
            //
            // Bounded rather than unbounded, but the bound is looser than it was, because the cost
            // it was protecting against has largely gone. It used to be 4 because each task could
            // hold a fully decoded 60 MP frame; `PerceptionProxy.measurementProxy` now reads a RAW
            // file's embedded preview, so a task in flight holds a few megabytes rather than a few
            // hundred. What remains is the FALLBACK — a body that embeds no usable preview still
            // pays for a real decode — so this stays bounded rather than becoming `cores`.
            let limit = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount - 2))
            await withTaskGroup(of: (URL, PhotoTriage.Verdict?).self) { group in
                var next = 0
                func start() {
                    guard next < pending.count else { return }
                    let url = pending[next]; next += 1
                    // .userInitiated: somebody pressed a button and is watching a progress bar.
                    //
                    // Through the disk cache: a verdict is a pure function of the file's bytes and
                    // the measurement geometry, both of which are in the cache key, so a shoot
                    // measured once costs one `stat` per frame on every later visit. A miss
                    // measures via `PhotoTriage.read` and writes through. Either way the result
                    // lands below exactly as a fresh measurement would — `triage` AND `focus`.
                    group.addTask(priority: .userInitiated) {
                        // The decode is on the scan lane, not on this pool thread: the group only
                        // bounds how many are asked for at once, Offload is what keeps them off
                        // the cooperative pool while they run.
                        (url, await Offload.run(.scan) { MediaCache.shared.verdict(for: url) })
                    }
                }
                for _ in 0..<min(limit, pending.count) { start() }

                // Published in BATCHES, not per completion. Every arriving frame used to publish
                // three times — `triage`, `focus`, progress — and with the `Best` filter active
                // each publish re-evaluates `visiblePhotos`, which sorts and regroups the whole
                // shoot; the Similar lens pays for `stripGroups` again on top. On a 437-frame
                // folder that is ~1300 SwiftUI invalidations each dragging an O(n log n) pass
                // across the main thread while the scan is trying to use it. Eight completions
                // per flush is one strip window's worth: the strip still fills in visibly, at a
                // fraction of the invalidations.
                let flushEvery = 8
                var batch: [(URL, PhotoTriage.Verdict)] = []
                @MainActor func flush(into state: AppState) {
                    for (url, verdict) in batch {
                        state.triage[url] = verdict
                        // The focus reading rides INSIDE the verdict — same 1200 px proxy, same
                        // `FocusMeasure.read`. Published separately as well because `softCount`,
                        // the Focus filter and the strip's soft badge all key off this dictionary,
                        // and a measurement moving house is not a reason to make three working
                        // things reach through a verdict for it.
                        state.focus[url] = verdict.focus
                    }
                    batch.removeAll(keepingCapacity: true)
                    state.focusScanProgress = Double(done) / Double(pending.count)
                    state.focusScanETA = eta.phrase(itemsLeft: pending.count - done)
                }

                for await (url, verdict) in group {
                    guard let self else { return }
                    // Cancellation is checked where the work is HANDED OUT as well as where it
                    // lands: `group.cancelAll()` stops the queue from issuing more decodes, which is
                    // the expensive half. The already-measured frames are kept — a verdict is a
                    // verdict whether or not you stayed to watch it arrive — which is why the
                    // trailing flush below runs on this path too.
                    if Task.isCancelled { group.cancelAll(); break }
                    if let verdict { batch.append((url, verdict)) }
                    done += 1
                    eta.recordCompletion()
                    if done % flushEvery == 0 { flush(into: self) }
                    start()          // keep `limit` in flight until the queue is empty
                }
                // The final partial batch: the last `pending.count % flushEvery` frames on a
                // normal finish, or whatever had already landed when the scan was cancelled —
                // but ONLY while this scan is still the current one. A cancelled scan's group can
                // take seconds to drain its in-flight decodes, and by then the next folder's scan
                // may own the dictionaries: an audit found this trailing flush re-publishing the
                // OLD folder's just-evicted triage entries over the new folder's, and the
                // epilogue below nil-ing the NEW scan's progress — which is also the re-entry
                // guard, so a third call in that window would have started a second concurrent
                // scan. The epoch is bumped on every start and every external cancel.
                if let self, self.scanEpoch == epoch { flush(into: self) }
            }
            guard let self, self.scanEpoch == epoch else { return }
            self.focusScanProgress = nil
            self.focusScanETA = nil
        }
    }

    // `readFocus` lived here and is gone: `PhotoTriage.read(url:)` does the same proxy-first decode
    // (ImageIO's decode-to-size where there is one, a real decode for RAW, materialised once) and
    // returns the focus reading inside a verdict. Two copies of the scan's decode path is how the
    // 1200 px proxy the soft/unusable thresholds were calibrated against quietly becomes two
    // different proxies.

    // MARK: What leaves the app

    /// Whether an export takes the photograph's position and the camera body's serial out with it.
    ///
    /// OFF by default, which is the owner's call and matches every other editor: metadata travelling
    /// with a photograph is the convention, and a photographer exporting for a client usually wants
    /// the camera, lens, date and exposure to survive. What was missing was any way to say no — the
    /// GPS fix and `BodySerialNumber` were re-encoded into every export and every batch frame, with
    /// nothing anywhere saying so.
    ///
    /// Persisted, because it is a property of how you work rather than of one export. A photographer
    /// who strips location does it every time, and asking them to remember a checkbox per file is how
    /// the one that matters gets missed.
    var stripLocationOnExport = UserDefaults.standard.bool(forKey: AppState.stripLocationKey) {
        didSet { UserDefaults.standard.set(stripLocationOnExport, forKey: AppState.stripLocationKey) }
    }
    static let stripLocationKey = "export.stripLocation"

    /// Whether the file handed to the share sheet carries the photograph's position.
    ///
    /// Deliberately NOT persisted, unlike `stripLocationOnExport`, and the polarity is reversed:
    /// off is the default and off means stripped. A remembered "include" from last month's hike
    /// is how a home address rides into a stranger's Messages thread — the rare cost here is
    /// re-ticking a box, the rare cost there is a leak, so the box resets. Same reasoning as
    /// `exportLabel`.
    var shareIncludeLocation = false
    /// The photograph whose share render is (or was last) in the picker — what
    /// `SharePresenter.onDidChoose` checks before logging the pick. Not published; nothing draws it.
    @ObservationIgnored var pendingSharePickURL: URL?

    /// True from share press to file-on-disk — the Share button's re-entry guard and spinner.
    /// Separate from `isProcessing`, which belongs to the status line and is set by half a dozen
    /// longer flows; a share must not un-busy an export or vice versa.
    var isPreparingShare = false

    // The rest of the export configuration. Persisted for the same reason: a photographer who
    // exports 2048 px sRGB JPEGs for a gallery does it every time, and re-choosing it per file is
    // how the one that matters gets exported at the wrong size.
    var exportFormatId = UserDefaults.standard.string(forKey: "export.format") ?? "jpeg" {
        didSet { UserDefaults.standard.set(exportFormatId, forKey: "export.format") }
    }
    var exportQuality = UserDefaults.standard.object(forKey: "export.quality") as? Double ?? 0.97 {
        didSet { UserDefaults.standard.set(exportQuality, forKey: "export.quality") }
    }
    /// 0 means full resolution. Stored as a plain number so the setting survives a schema change.
    var exportLongEdge = UserDefaults.standard.object(forKey: "export.longEdge") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(exportLongEdge, forKey: "export.longEdge") }
    }
    var exportColorSpaceId = UserDefaults.standard.string(forKey: "export.colorSpace") ?? "sRGB" {
        didSet { UserDefaults.standard.set(exportColorSpaceId, forKey: "export.colorSpace") }
    }
    /// HDR highlights in HEIC exports of RAW files (D28). On by default: the owner judged the
    /// samples on an HDR screen and chose it, and a viewer without HDR sees the edit unchanged.
    var exportHDR = UserDefaults.standard.object(forKey: "export.hdr") as? Bool ?? true {
        didSet { UserDefaults.standard.set(exportHDR, forKey: "export.hdr") }
    }
    var exportNamingId = UserDefaults.standard.string(forKey: "export.naming") ?? "descriptive" {
        didSet { UserDefaults.standard.set(exportNamingId, forKey: "export.naming") }
    }

    var exportFormat: ImageWriter.Format {
        switch exportFormatId {
        case "png":    return .png
        case "tiff16": return .tiff16
        case "heic":   return .heic(quality: exportQuality)
        default:       return .jpeg(quality: exportQuality)
        }
    }
    var exportSize: ImageWriter.Size {
        exportLongEdge > 0 ? .longEdge(exportLongEdge) : .fullResolution
    }

    /// What the single-photo export button says it will do.
    ///
    /// **It used to be the hard-coded string "Export full-res" while the run honoured
    /// `exportLongEdge`, which is persisted** — so a photographer who once chose 2048 px got a
    /// 2048 px file, every time afterwards, from a button that promised full resolution, with
    /// nothing on screen to say otherwise. The button's name was a lie and the setting that made it
    /// one was invisible until the panel was already open. Now the label reads the setting.
    var exportOneButtonLabel: String {
        exportLongEdge > 0 ? "Export \(exportLongEdge) px" : "Export full-res"
    }

    var exportOneButtonHelp: String {
        exportLongEdge > 0
            ? "Render this photo with its long edge at \(exportLongEdge) px — the size you chose "
                + "last time. Change it under Size in the export panel."
            : "Render this photo at its full resolution."
    }
    var exportColorSpace: ImageWriter.ColorSpace {
        ImageWriter.ColorSpace(rawValue: exportColorSpaceId) ?? .sRGB
    }
    var exportNaming: ExportNaming.Scheme {
        ExportNaming.Scheme(rawValue: exportNamingId) ?? .descriptive
    }

    /// The photographer's own word for this export — a place, a client, an event.
    ///
    /// **Deliberately not persisted, and cleared when the shoot changes.** Every other export
    /// setting here is a statement about how someone works and is remembered; this one is a
    /// statement about *this shoot*, and a remembered "Tuscany" is how a Reykjavik wedding gets
    /// delivered labelled Tuscany. Same reasoning as `exportKeepersOnly`, with a worse failure:
    /// that one exports the wrong count, this one puts the wrong word on a client's files.
    var exportLabel = ""

    /// A word pinned to the FRONT of every exported name, and one pinned to the END.
    ///
    /// **Remembered.** These were deliberately not persisted, on the same reasoning as
    /// `exportLabel` — a remembered affix delivers next month's wedding under last month's client
    /// name. The owner reported the loss as a bug, and on reflection the reasoning was right about
    /// the label and wrong about these: `v2`, `-edited`, a studio's standing prefix are *habits*,
    /// which is exactly the test the scheme above is already remembered by. Retyping a habit before
    /// every export is a tax paid every time to prevent a mistake that is rare.
    ///
    /// The dangerous case is handled better by SHOWING than by forgetting. Both fields are built
    /// pre-filled from these values and sit directly above a live example of the resulting filename
    /// (`refreshNamingExample`), so a stale prefix is on screen, spelled out, before anything is
    /// written. Forgetting hid the setting; remembering it and printing it does not.
    ///
    /// `exportLabel` stays per-shoot. It is the one that is a statement about *this* job by
    /// definition, and it is already cleared when the shoot changes.
    var exportPrefix = UserDefaults.standard.string(forKey: "export.prefix") ?? "" {
        didSet { UserDefaults.standard.set(exportPrefix, forKey: "export.prefix") }
    }
    var exportSuffix = UserDefaults.standard.string(forKey: "export.suffix") ?? "" {
        didSet { UserDefaults.standard.set(exportSuffix, forKey: "export.suffix") }
    }

    /// What the label will actually look like in a filename, or nil when there is nothing to show.
    /// The panel prints this, because the sanitiser lowercases and hyphenates and nobody should
    /// have to discover that after the files are written.
    var exportLabelPreview: String? {
        let clean = ExportNaming.labelToken(exportLabel)
        return clean.isEmpty ? nil : clean
    }

    var exportMetadata: ImageWriter.MetadataPolicy {
        stripLocationOnExport ? .withoutLocation : .asShot
    }

    /// Whether opening ONE photograph also lists the rest of its folder in the strip.
    ///
    /// On by default, because a shoot is the unit of work here — culling, batch apply and the arrow
    /// keys all operate on the strip, and an editor that opens exactly one file makes all three
    /// useless. But it was never stated anywhere, so opening a single frame and watching a folder
    /// appear read as the app doing something it had not been asked to do. Reported exactly that way.
    ///
    /// Now it is a choice, surfaced in the Open panel and remembered. Applies to drops as well as the
    /// panel: it is a statement about how someone works, not about one gesture.
    ///
    /// Note this only governs LISTING. Nothing in the folder is read — no EXIF, no sidecars, no
    /// thumbnails — until the strip is unfolded; see `loadFolderDetailIfVisible`.
    var includeFolderOnOpen = UserDefaults.standard.object(forKey: AppState.includeFolderKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeFolderOnOpen, forKey: AppState.includeFolderKey) }
    }
    static let includeFolderKey = "open.includeFolder"

    /// Not persisted, on purpose: which photos to export is a per-shoot decision, and a remembered
    /// "kept only" from last week is how someone exports three photos and believes they exported
    /// thirty.
    var exportKeepersOnly = false

    /// The photos an "Export edited" run will write, in filmstrip order. Pure and separated from
    /// the export loop so the rule is testable without rendering anything.
    ///
    /// A frame qualifies two ways, and the second is what makes shoot looks mean anything: it
    /// carries a hand-made edit, OR the shoot's look claims it. Before, applying a look to four
    /// hundred frames and pressing Export wrote only the handful you had also touched by hand —
    /// which is the feature appearing to do nothing.
    func exportTargets(keepersOnly: Bool) -> [URL] {
        folderPhotos.filter { url in
            (editedURLs.contains(url) || effectiveStyle(for: url) != nil)
                && (!keepersOnly || flags[url] == .keep)
        }
    }

    /// How many frames an export would write — hand-edited or claimed by the shoot's look. Drives
    /// the button's label so it says what it will do.
    var exportableCount: Int { exportTargets(keepersOnly: false).count }

    /// What the group export will actually write, in filmstrip order.
    ///
    /// **A selection is the scope**, exactly as it already is for `Apply to shoot` (`applyScope`) —
    /// export was the one action in the app that ignored the selection entirely, so "export these
    /// four" meant selecting four frames, watching the button carry on saying 126, and having no
    /// way to say it. Note the deliberate difference from `exportTargets`: a selected frame is
    /// exported whether or not it carries an edit, because pointing at a frame and asking for it IS
    /// the request. Requiring an edit as well would silently drop frames the photographer had just
    /// picked by hand, which is the failure that is impossible to see in a folder of results.
    func exportScope() -> [URL] {
        guard selectedPhotos.isEmpty else {
            return folderPhotos.filter { selectedPhotos.contains($0) }
        }
        return exportTargets(keepersOnly: exportKeepersOnly)
    }

    /// What the group export button says it will do — a SCOPE and a count, not a bare number.
    ///
    /// It used to read "Export 40", which names neither what those 40 are nor the fact that the
    /// panel's Kept-only checkbox could narrow them: the count came from `exportableCount`, which
    /// ignores `exportKeepersOnly`, so the button could promise 40 and write 12. Now the number is
    /// the scope's own count and the word beside it says which scope produced it.
    var exportButtonLabel: String {
        if !selectedPhotos.isEmpty { return "Export \(selectedPhotos.count) selected" }
        return "Export \(exportScope().count) edited"
    }

    /// What the export button promises. It splits the count because the two halves cost wildly
    /// different amounts of time: a hand-made edit renders from a stored recipe in a moment, while a
    /// frame carried by the shoot's look has to be read and measured first. Someone about to export
    /// four hundred adapted frames should know that before they press it, not while they wait.
    var exportEditedHelp: String {
        if !selectedPhotos.isEmpty {
            let n = selectedPhotos.count
            return "Render the \(n) frame\(n == 1 ? "" : "s") you have selected, edited or not. "
                + "Clear the selection to export everything this shoot's look claims."
        }
        let targets = exportTargets(keepersOnly: exportKeepersOnly)
        let byHand = targets.filter { editedURLs.contains($0) }.count
        let byLook = targets.count - byHand
        if byLook == 0 {
            return "Render every photo you have edited in this shoot, each with its own edit"
        }
        if byHand == 0 {
            return "Render \(byLook) photo\(byLook == 1 ? "" : "s") in the shoot's look — each one is "
                + "read and adapted to its own frame, so this takes a few seconds per photo"
        }
        return "Render \(byHand) hand-edited photo\(byHand == 1 ? "" : "s") plus \(byLook) in the "
            + "shoot's look. The adapted ones are read individually and take a few seconds each."
    }

    /// Same idea for Batch apply. Not persisted, same reason as `exportKeepersOnly`.
    var batchKeepersOnly = false

    /// The photos a batch run over the open shoot will adapt, in filmstrip order. An edit is not
    /// required — batch creates edits — so the only narrowing is the Keep flag when asked.
    func batchTargets(keepersOnly: Bool) -> [URL] {
        folderPhotos.filter { !keepersOnly || flags[$0] == .keep }
    }

    var keeperCount: Int { folderPhotos.filter { flags[$0] == .keep }.count }
    var rejectCount: Int { folderPhotos.filter { flags[$0] == .reject }.count }

    func setFlag(_ flag: PhotoFlag, for url: URL) {
        FlagStore.toggle(flag, for: url)
        flags[url] = FlagStore.flag(for: url)
    }

    /// Flag the open photo and step to the next one — the whole point of a cull pass is that one
    /// keystroke both decides and advances.
    func flagCurrentAndAdvance(_ flag: PhotoFlag) {
        guard let url = imageURL else { return }
        setFlag(flag, for: url)
        Task { await advance(by: 1) }
    }

    /// Move through the folder in the order the strip shows.
    func advance(by step: Int) async {
        let list = visiblePhotos
        guard let url = imageURL, let index = list.firstIndex(of: url), list.count > 1 else { return }
        let next = list[(index + step + list.count) % list.count]
        await openPhoto(next)
    }
    /// Frames dismissed from the strip this session. Held separately because opening any photo
    /// re-scans the folder — without this, a dismissed frame simply reappeared.
    @ObservationIgnored private var dismissedURLs: Set<URL> = []
    /// Full editing state per photo, so switching away and back is instant and lossless — no
    /// re-running the model. Bounded, because each entry pins decoded images.
    @ObservationIgnored var sessions: [URL: PhotoSession] = [:]
    @ObservationIgnored private var sessionOrder: [URL] = []
    private static let maxSessions = 8

    /// Put a mask measured on one image onto another's extent.
    ///
    /// Masks are decided at 768 px and drawn at 1200 px, and `CIBlendWithMask` needs the two to
    /// line up — a mask covering part of the image extent does not blend, it clips. Nothing real is
    /// lost in the scale: Vision hands back a fixed-size buffer whatever resolution it is given,
    /// and `SkyMask` classifies on a 160-px grid, so a mask has always been an upscale of something
    /// small. Returns the mask untouched when it is already the right size.
    /// `nonisolated` because it is pure — extent arithmetic and a transform, no state. The fine
    /// render calls it from a detached task (see `fineRender`), and the alternative to saying so is
    /// hopping to the main actor to scale a mask, which is the opposite of the point.
    nonisolated static func scaleMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let from = mask.extent
        guard !from.isInfinite, from.width > 0, from.height > 0,
              !extent.isInfinite, extent.width > 0, extent.height > 0,
              from.size != extent.size else { return mask }
        return mask
            .transformed(by: CGAffineTransform(scaleX: extent.width / from.width,
                                               y: extent.height / from.height))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x - from.origin.x,
                                               y: extent.origin.y - from.origin.y))
            .cropped(to: extent)
    }

    /// Which photographs are currently held in the cache. Read-only on purpose — `openPhoto` and
    /// `stashCurrentSession` are the only things that may write it.
    var cachedSessionURLs: Set<URL> { Set(sessions.keys) }

    /// The cached frames an apply over `scope` has to throw away, so they are re-read against the
    /// look that was just applied rather than restored as they were under the old one.
    ///
    /// Pure over the keys it is handed, so the rule is checkable without decoding a photograph.
    /// Two frames are deliberately spared: the one whose pixels are loaded (the apply updates it in
    /// place, and re-reading it would throw away a decode someone is looking at), and anything
    /// carrying a hand edit, which outranks the shoot's look and is therefore unaffected by it.
    func staleSessionURLs(coveredBy scope: [URL], cached: Set<URL>) -> Set<URL> {
        let covered = Set(scope)
        return cached.filter { covered.contains($0) && $0 != loadedURL && !editedURLs.contains($0) }
    }
    private var thumbnails: [URL: NSImage] = [:]
    /// URLs whose thumbnail is being fetched, so a redrawn strip doesn't queue the same work twice.
    @ObservationIgnored private var thumbnailsInFlight: Set<URL> = []

    /// A filmstrip thumbnail, **never decoded on the calling thread**.
    ///
    /// This used to decode inline. Called from `FilmstripView.cell` during view-body evaluation,
    /// that put a full image decode on the main thread once per visible cell — and for a folder of
    /// 60 MP RAWs it meant dozens of full RAW decodes before SwiftUI could finish a single layout
    /// pass. The window could not draw at all, which read as "the app won't open my photos".
    ///
    /// Now: return whatever is cached, start a background fetch for anything missing, and publish
    /// it when it arrives. A cell with no thumbnail yet simply shows its placeholder.
    /// Decoded thumbnails waiting to be published, and the timer that publishes them together.
    ///
    /// `thumbnails` is `@Published`, so every arriving thumbnail used to be its own update of the
    /// whole view tree. Dragging the strip open by one row reveals a dozen cells at once, which
    /// meant a dozen full passes in the middle of a gesture — the "jumpy" in a jumpy resize — and
    /// scanning a shoot did the same thing hundreds of times over. Buffered and flushed together,
    /// a burst becomes one update.
    @ObservationIgnored private var thumbnailBuffer: [URL: NSImage] = [:]
    @ObservationIgnored private var thumbnailFlushScheduled = false

    private func scheduleThumbnailFlush() {
        guard !thumbnailFlushScheduled else { return }
        thumbnailFlushScheduled = true
        // Long enough to gather a burst, short enough that a thumbnail never looks slow to appear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.thumbnailFlushScheduled = false
            guard !self.thumbnailBuffer.isEmpty else { return }
            self.thumbnails.merge(self.thumbnailBuffer) { _, new in new }   // one publish, not N
            self.thumbnailBuffer.removeAll()
        }
    }

    func thumbnail(for url: URL) -> NSImage? {
        // The buffer counts as a hit: a decoded thumbnail that has not been flushed yet must not
        // be decoded a second time, and must not be reported missing to a cell about to draw.
        if let hit = thumbnails[url] ?? thumbnailBuffer[url] { return hit }
        // A frame that could not be thumbnailed stays failed for the session. Without this an
        // unsupported or corrupt file re-queued an ImageIO open on every evaluation of its cell —
        // and the strip evaluates often.
        guard !thumbnailsInFlight.contains(url), !thumbnailFailures.contains(url) else { return nil }
        thumbnailsInFlight.insert(url)
        Task { [weak self] in
            // Returns a CGImage rather than an NSImage: NSImage's Sendable conformance exists on
            // the macOS 27 SDK and is unavailable on the one CI builds against, so handing one out
            // of a detached task compiles here and fails there. CGImage is Sendable on both, and
            // the NSImage is wanted on the main actor anyway.
            let cg = await Offload.run(.thumbnail, qos: .utility) {
                PhotoBrowser.thumbnailCG(for: url)
            }
            let image = cg.map { NSImage(cgImage: $0, size: .zero) }
            guard let self else { return }
            self.thumbnailsInFlight.remove(url)
            if let image {
                self.thumbnailBuffer[url] = image
                self.scheduleThumbnailFlush()
            } else {
                self.thumbnailFailures.insert(url)
            }
        }
        return nil
    }
    @ObservationIgnored private var thumbnailFailures: Set<URL> = []

    /// How many masks are actually doing something, for the folded section's badge. A collapsed
    /// section must still say whether there is anything inside it, or folding it away hides work.
    var maskCountLabel: String? {
        let active = baseMaskIds.filter { maskEnabled[$0] ?? true }.count + userMasks.count
        return active > 0 ? "\(active)" : nil
    }

    /// The filename Kelvin suggests for an export — built from what it understood about the
    /// photo, so a folder of exports is searchable instead of a wall of `kelvin-edit`.
    func suggestedExportName(ext: String = "jpg") -> String {
        guard let url = imageURL else { return "\(Branding.exportStem)." + ext }
        let look = Self.exportLookName(lookId: activeLookId,
                                       style: candidates.first { $0.id == selectedCandidateId }?.label)
        return ExportNaming.filename(for: url, perception: perception, look: look, ext: ext,
                                     scheme: exportNaming, label: exportLabel,
                                     prefix: exportPrefix, suffix: exportSuffix)
    }

    /// The look token an export's filename carries: the creative look's name when one is on the
    /// frame ("Portrait film"), otherwise the style's. One rule for the single export, a hand-edited
    /// frame in a batch and a frame the shoot's look carries (D29) — so the same choice exported
    /// three ways lands under one name, rather than `_portrait-film` from the canvas and `_soft`
    /// from the batch for identical pixels. The preset wins because it is the more specific thing
    /// the photographer chose; the style is the default underneath every frame.
    static func exportLookName(lookId: String?, style: String?) -> String? {
        lookId.flatMap(LookPreset.named)?.name ?? style
    }

    /// "12 Mar, 14:03" from an ISO timestamp — a restored edit should say *when*, not show a
    /// machine string.
    static func friendlyDate(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return "an earlier session" }
        let f = DateFormatter()
        f.dateFormat = "d MMM, HH:mm"
        return f.string(from: date)
    }

    // MARK: Reusing a read across near-duplicates
    //
    // A burst of twenty frames of one pose is one scene: same subject, same light, same problems.
    // Reading it twenty times costs twenty generations — measured at ~6.5 s each, and measured to be
    // dominated by writing the answer rather than by looking at the photograph, so a smaller image
    // would not have helped. Reading it once and reusing the answer costs one.
    //
    // THIS DOES NOT SHARE ANY NUMBERS. The model only ever returns categories — scene, subject,
    // lighting, what is technically wrong — and every actual parameter is computed per frame from
    // that frame's own histogram and EXIF. Sharing "backlit portrait, subject underexposed" across a
    // burst is sharing a true statement about all of them; the exposure each one gets is still its
    // own. Non-negotiable #1 is untouched.
    //
    // The fingerprint is the same 64-bit difference hash the Similar grouping uses, at the same
    // threshold, so "close enough to reuse" means exactly what "close enough to group" means — one
    // definition of near-duplicate in the app rather than two that can disagree.

    @ObservationIgnored private var perceptionBySignature: [(signature: PhotoTriage.Signature, perception: Perception)] = []
    private static let maxRememberedReads = 32

    /// The signature for `url`, from the scan if it has run, measured now if not. Cheap either way
    /// now that a RAW's embedded preview is enough to measure.
    /// The frame's difference-hash fingerprint, from the scan if it has already measured this one and
    /// from the file if not.
    ///
    /// **The read goes off the main actor and the proxy size does not change.** This ran on the main
    /// thread, twice per photograph opened — once to look for a reusable read and once to remember
    /// the new one — and `measurementProxy` is a file open and a decode. On a share that was two
    /// network decodes blocking the window per frame, which is most of what "non-responsive over my
    /// NAS" meant.
    ///
    /// Still `PerceptionProxy.measurementProxy` at `PhotoTriage.proxyEdge`, deliberately, even though
    /// `loadPhoto` has a 1200 px proxy of the same photograph sitting right there. They are not the
    /// same picture: for RAW, `measurementProxy` takes the camera's embedded preview while the edit
    /// proxy is Apple's real decode, and a difference hash over one does not match a difference hash
    /// over the other. The scan populates `triage` from `measurementProxy`, and these fingerprints are
    /// compared against each other, so switching source here would silently change which frames read
    /// as near-duplicates. Moving the call is the fix; changing what it measures is a different
    /// decision and not one to make by accident.
    private func signature(for url: URL) async -> PhotoTriage.Signature? {
        if let known = triage[url]?.signature { return known }
        return await Offload.run(.scan) {
            // Speculative, so an evicted frame stays in iCloud and simply has no fingerprint yet.
            guard !CloudFile.isEvicted(url),
                  let proxy = PerceptionProxy.measurementProxy(url, maxEdge: PhotoTriage.proxyEdge)
            else { return nil }
            return PhotoTriage.signature(of: proxy)
        }
    }

    private func reusablePerception(for url: URL) async -> Perception? {
        guard let mine = await signature(for: url), mine.isMeasurable else { return nil }
        // An unmeasurable fingerprint means "no signal", not "unique" — never reuse against one.
        return perceptionBySignature.first {
            $0.signature.isMeasurable
                && $0.signature.distance(to: mine) <= PhotoTriage.nearDuplicateDistance
        }?.perception
    }

    private func rememberPerception(_ perception: Perception, for url: URL) async {
        readingNotes[url] = .some(perception.notes)
        guard let signature = await signature(for: url), signature.isMeasurable else { return }
        perceptionBySignature.append((signature, perception))
        if perceptionBySignature.count > Self.maxRememberedReads {
            perceptionBySignature.removeFirst()
        }
    }

    /// What the model said it saw, for the panel — the categorical read on one line, and its own
    /// sentence beneath.
    ///
    /// Deliberately not a confidence number. A model's stated confidence is the least reliable thing
    /// it produces, and putting 0.82 next to a description invites it to be read as a measurement
    /// when everything else on this screen genuinely is one.
    var sceneSummary: (headline: String, note: String?)? {
        guard let p = perception else { return nil }
        // `.other` is not said: it is the constant the Vision read leaves the scene at (D27), so on
        // every photograph it would be the same word, and a word that never changes says nothing.
        var parts: [String] = p.scene == .other ? [] : [p.scene.rawValue]
        if let light = ExportNaming.descriptor(for: p.lighting.condition) {
            parts.append(light.replacingOccurrences(of: "-", with: " "))
        }
        if p.subject.present, p.subject.type != .none {
            // The model's own name for the subject ("sea stack", "bride") reads better than the
            // category word — but it is free text, so it appears here on the SAME terms as
            // `notes`: display only, never something a decision branches on.
            parts.append(p.subject.label ?? p.subject.type.rawValue
                .replacingOccurrences(of: "-", with: " "))
        }
        if !p.problems.isEmpty {
            parts.append(p.problems.map(\.rawValue).joined(separator: ", "))
        }
        let note = p.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        if parts.isEmpty { parts.append("no single subject") }
        return (parts.joined(separator: " · "), (note?.isEmpty == false) ? note : nil)
    }

    /// The current edit, in the form that goes to disk. Internal rather than private so the
    /// round-trip test can save exactly what the app saves.
    func currentSavedEdit() -> SavedEdit {
        SavedEdit(styleId: selectedCandidateId, global: edit, userMasks: userMasks,
                  maskEnabled: maskEnabled, maskStrength: maskStrength,
                  straighten: straighten, hsl: hsl, blackAndWhite: activeRecipe?.blackAndWhite,
                  lookId: activeLookId,
                  healSpots: healSpots.isEmpty ? nil : healSpots,
                  // The composed recipe, so this edit can be re-rendered without re-perceiving the
                  // photograph. See SavedEdit.recipe.
                  recipe: activeRecipe,
                  savedAt: ISO8601DateFormatter().string(from: Date()),
                  // Nil rather than "" when the background hash has not landed yet. `contentHint` is
                  // provenance and is explicitly not used for lookup, so an edit saved in the first
                  // moment after opening a large file simply records no hint — which is the same
                  // thing every sidecar written before the field existed records.
                  contentHint: imageId.isEmpty ? nil : imageId)
    }

    /// Write the edit for `url` if it differs from what Kelvin generated, or clear it if the user
    /// has reset back to the candidate — otherwise a stale file would keep resurrecting an edit
    /// they undid.
    private func persistEdit(for url: URL) {
        if isTouched { EditStore.save(currentSavedEdit(), for: url) }
        // Untouched is "no edit" only when nothing is parked. Work left on another candidate is
        // still this photograph's work — `SavedEdit` holds one look, so the file keeps the last one
        // saved rather than being deleted because the look on screen happens to be fresh.
        else if candidateWork.isEmpty { EditStore.remove(for: url) }
    }

    /// Has this photograph been edited at all — the ONE definition, used everywhere.
    ///
    /// This test existed in three places, written out longhand each time, and every copy omitted
    /// the same things: the mask panel's dictionaries and the active look. Two consequences, and
    /// the second is the bad one.
    ///
    /// Turn off the sky mask, or change its strength, or adjust it, and the photo did not count as
    /// edited — so no dot in the strip, and nothing saved. Then, because `persistEdit` takes the
    /// other branch when untouched, reverting the globals while KEEPING a mask change did not
    /// merely fail to save: it called `EditStore.remove` and deleted the sidecar that was already
    /// on disk.
    ///
    /// One property, so the next thing added to the edit surface has one place to be declared
    /// rather than three places to be forgotten.
    ///
    /// "Changed" means changed from what the APP put up — the candidate, plus the creative look the
    /// shoot carries onto this frame, if any (D29, `carriedLook`). On a frame nobody claimed that
    /// is the bare candidate, exactly as before.
    var isTouched: Bool {
        candidateStateDiffersFromPutUp
            || !userMasks.isEmpty
            || straighten != 0
            || !healSpots.isEmpty
            || !maskAdjustments.isEmpty
            || !maskFeather.isEmpty
            || !maskTightness.isEmpty
            || !maskInvert.isEmpty
            // Explicitly-set enable/strength: a mask switched OFF is an edit, and an untouched
            // photo has no entries here at all.
            || !maskEnabled.isEmpty
            || !maskStrength.isEmpty
    }

    /// Whether the globals, the per-band colour or the creative look differ from what the app put up
    /// for the candidate on screen: its own values, with the shoot's carried look composed on top
    /// when there is one. The part of "touched" that `isTouched` and the candidate-parking test
    /// share, so the two cannot disagree about what a carried look is.
    ///
    /// The carried look is composed by `LookPreset.apply(to:)` onto the same `editBaseline`
    /// `composeLook` starts from, so a frame the app put up compares equal to itself exactly — and
    /// a photographer who takes the look off, swaps it, or moves a slider on top of it is editing.
    private var candidateStateDiffersFromPutUp: Bool {
        let carried = carriedLook
        var putUp = editBaseline
        carried?.apply(to: &putUp)
        return edit != putUp || hsl != (carried?.hsl ?? [:]) || activeLookId != carried?.id
    }

    /// Restore a saved edit onto the freshly-generated candidates. Internal rather than private
    /// so the round-trip test can reopen exactly the way a new session does.
    func apply(_ saved: SavedEdit) {
        if let styleId = saved.styleId, candidates.contains(where: { $0.id == styleId }) {
            selectCandidate(id: styleId)      // sets the baseline for this style first
        }
        edit = saved.global
        userMasks = saved.userMasks
        rekeyInstanceMasks()
        maskEnabled = saved.maskEnabled
        maskStrength = saved.maskStrength
        straighten = saved.straighten
        hsl = saved.hsl
        // The look comes back BEFORE the recipe is rebuilt: `updateActiveRecipe` derives the
        // mono conversion and the look's curve from `activeLookId`, so restoring it after (or
        // never, which is what shipped) rebuilt the recipe with the conversion stripped — a
        // mono-looked photo reopened in colour, and the next save persisted the loss. The
        // globals need no such step; they were saved as absolutes and arrived with `edit` above.
        //
        // A sidecar from before `lookId` existed can still name its look: the only source of a
        // `blackAndWhite` mix IS a look, so the mix identifies it in the library.
        activeLookId = saved.lookId
            ?? saved.blackAndWhite.flatMap { mix in LookPreset.library.first { $0.mono == mix }?.id }
        healSpots = saved.healSpots ?? []
        brushCache = [:]
        updateActiveRecipe()
        resetHistory()
    }

    /// The photo whose decoded images are actually in memory right now.
    ///
    /// NOT the same thing as `imageURL`, and the difference is load-bearing. `imageURL` is what the
    /// app is *showing you*, and `loadPhoto` sets it the moment you pick a photo — seconds before
    /// the decode finishes. `loadedURL` is what is actually in `fullResCI`/`proxyCI`/`original`, and
    /// it only moves when a decode lands. Everything that files the current state away has to key
    /// on this one: keyed on `imageURL`, opening a third photo while the second was still decoding
    /// filed the FIRST photo's images, edit and sidecar under the SECOND photo's URL, and reopening
    /// that frame from the strip then showed someone else's picture.
    /// Internal, not private, so the photo-switch rules below can be pinned by test.
    @ObservationIgnored var loadedURL: URL?

    /// Whether the per-photo state has been torn down but `loadedURL` has not moved on yet.
    ///
    /// The window between `clearPerPhotoState` and the new decode landing is the one place where
    /// `loadedURL` describes a photograph the rest of the state no longer does — deliberately, so a
    /// failed load can be retried. Anything that FILES state away in that window would file an empty
    /// panel under the previous photograph: overwriting its session, and, because the cleared state
    /// reads as untouched, deleting its saved edit off disk. `dismiss` already defends against
    /// exactly this by nil-ing `loadedURL` first; this covers every other route into the window.
    @ObservationIgnored var perPhotoStateIsCleared = false
    /// Why the open photograph has no candidates, when the answer is "it could not be read".
    var loadFailure: String?

    /// Capture the current photo's state before leaving it.
    func stashCurrentSession() {
        guard let url = loadedURL, let full = fullResCI, let proxy = proxyCI else { return }
        // Nothing here belongs to `url` any more — see `perPhotoStateIsCleared`. The outgoing photo
        // was already stashed intact on the way into the clear, so there is nothing to lose.
        guard !perPhotoStateIsCleared else { return }
        let session = PhotoSession(
            url: url, imageId: imageId, fullResCI: full, proxyCI: proxy,
            originalPreviewImage: original.flatMap { $0.url == url ? $0.image : nil },
            perception: perception,
            candidates: candidates, openedInByRule: openedInByRule,
            proxyMaskBitmaps: proxyMaskBitmaps,
            subjectInstances: subjectInstances,
            localMeasure: localMeasure,
            healSpots: healSpots,
            capture: capture, activeLookId: activeLookId,
            maskAdjustments: maskAdjustments, maskFeather: maskFeather,
            maskTightness: maskTightness, maskInvert: maskInvert,
            selectedCandidateId: selectedCandidateId, edit: edit, editBaseline: editBaseline,
            baseMasks: baseMasks, maskEnabled: maskEnabled, maskStrength: maskStrength,
            userMasks: userMasks, straighten: straighten, hsl: hsl)
        sessions[url] = session
        sessionOrder.removeAll { $0 == url }
        sessionOrder.append(url)
        // `isTouched`, the one definition, read off the live state the session was just built
        // from. `PhotoSession` used to carry a longhand copy of it, and that copy could not know
        // that a look the shoot carried onto this frame (D29) is not an edit — so every frame of a
        // Portrait-film shoot would have been dotted as edited the moment you stepped off it.
        if isTouched { editedURLs.insert(url) } else { editedURLs.remove(url) }
        persistEdit(for: url)
        while sessionOrder.count > Self.maxSessions, let oldest = sessionOrder.first {
            sessions.removeValue(forKey: oldest); sessionOrder.removeFirst()
        }
    }

    /// Drop everything derived from the photograph being left behind.
    ///
    /// Not the same as `closeCurrentPhoto`, which also clears the URL and returns to the empty
    /// state — a switch is arriving somewhere rather than leaving. `loadedURL` deliberately stays
    /// put until the new photo actually loads, so a failed load can still be retried.
    func clearPerPhotoState() {
        activeRecipe = nil; preview.active = nil; original = nil; preview.lastRenderedCI = nil; preview.histogram = nil
        candidates = []; selectedCandidateId = nil; perception = nil; openedInByRule = nil
        activeCraftIssues = []; lastCraftReading = nil; exhaustedFixes = []
        userMasks = []; paintingMaskId = nil; tappingMaskId = nil; selectedMask = nil; pickingInstance = false
        subjectInstances = []; highlightedInstanceId = nil
        proxyMaskBitmaps = [:]; brushCache = [:]; localMeasure = .none
        healSpots = []; healToolActive = false
        baseMasks = []; maskEnabled = [:]; maskStrength = [:]
        maskAdjustments = [:]; maskFeather = [:]; maskTightness = [:]; maskInvert = [:]
        hsl = [:]; straighten = 0; activeLookId = nil
        // The sliders too. Left standing, the panel showed the outgoing photograph's numbers under
        // the incoming one's name for the whole decode, and a nudge in that window started from them.
        edit = .neutral; editBaseline = .neutral
        candidateWork = [:]; loadFailure = nil
        showingOriginal = false
        // The grid is four renders of the photograph being left behind, and the comparison it
        // offers is not a comparison of the one arriving.
        comparing = false; compareRenders = [:]; comparePartnerId = nil
        // Per-PHOTOGRAPH, not per-shoot: an audit found the folder-change reset alone let a tick
        // survive a cached-session hop into a different shoot, and linger invisibly on frames
        // whose checkbox is hidden. Including a location is a decision about one photograph.
        shareIncludeLocation = false
        perPhotoStateIsCleared = true
        // A commit coalescing from the outgoing photograph must not fire against the incoming one.
        commitToken += 1
    }

    /// Put a previously-edited photo back exactly as it was.
    func restore(_ s: PhotoSession) {
        // THIS photograph is now the one being waited for. Only `loadPhoto` used to say so, so a hop
        // A → B (still decoding) → A (cached) left B's decode, its Vision passes and eight candidate
        // renders all passing their `isCurrent` checks — competing with A's live renders on the
        // render lane, and landing B's status lines over A's. Claiming the request and cancelling
        // B's read makes every one of those checks answer "no".
        Self.latestRequest.set(s.url)
        perceiveTask?.cancel()
        imageURL = s.url; imageId = s.imageId
        loadedURL = s.url
        perPhotoStateIsCleared = false
        // Per-PHOTOGRAPH, like the reset in `clearPerPhotoState` — and this is the path that reset
        // could not see. A cached hop never reaches `loadPhoto`, so without this a tick made for one
        // frame was still ticked on the next one, whose checkbox may not even be on screen.
        shareIncludeLocation = false
        fullResCI = s.fullResCI; proxyCI = s.proxyCI
        original = s.originalPreviewImage.map { TaggedPreview(url: s.url, image: $0) }
        perception = s.perception; candidates = s.candidates
        openedInByRule = s.openedInByRule
        proxyMaskBitmaps = s.proxyMaskBitmaps
        subjectInstances = s.subjectInstances
        highlightedInstanceId = nil
        localMeasure = s.localMeasure
        healSpots = s.healSpots
        // Restored, not left standing. Every one of these was previously carried over from
        // whichever photo happened to be open before.
        capture = s.capture
        activeLookId = s.activeLookId
        maskAdjustments = s.maskAdjustments; maskFeather = s.maskFeather
        maskTightness = s.maskTightness; maskInvert = s.maskInvert
        selectedCandidateId = s.selectedCandidateId
        edit = s.edit; editBaseline = s.editBaseline
        baseMasks = s.baseMasks; maskEnabled = s.maskEnabled; maskStrength = s.maskStrength
        userMasks = s.userMasks; straighten = s.straighten; hsl = s.hsl
        brushCache = [:]; selectedMask = nil; paintingMaskId = nil; tappingMaskId = nil; pickingInstance = false
        zoom = 1; pan = .zero; showingOriginal = false
        comparing = false; compareRenders = [:]; comparePartnerId = nil
        updateActiveRecipe()
        resetHistory()
        statusMessage = "\(s.url.lastPathComponent) · picking up where you left off"
        isProcessing = isExporting   // a batch export still running owns the flag; see `loadPhoto`
    }

    /// Close the current photo and go back to the empty state. The edit is saved first — closing
    /// is not discarding — and the session cache is kept, so reopening from the strip is instant.
    func closeCurrentPhoto() {
        stashCurrentSession()
        imageURL = nil; loadedURL = nil
        // Every early return in `loadPhoto` guards on `imageURL == url` and bails without reaching
        // the `isProcessing = false` at the end — so closing a photo mid-decode left the empty
        // state showing a spinner that never stopped.
        isProcessing = false
        fullResCI = nil; proxyCI = nil
        candidates = []; selectedCandidateId = nil; openedInByRule = nil
        activeRecipe = nil; preview.active = nil; original = nil
        preview.lastRenderedCI = nil; preview.histogram = nil; activeCraftIssues = []; lastCraftReading = nil; exhaustedFixes = []
        userMasks = []; paintingMaskId = nil; tappingMaskId = nil; selectedMask = nil; pickingInstance = false
        subjectInstances = []; highlightedInstanceId = nil
        brushCache = [:]
        proxyMaskBitmaps = [:]; healSpots = []; healToolActive = false
        zoom = 1; pan = .zero; showingOriginal = false
        comparing = false; compareRenders = [:]; comparePartnerId = nil
        statusMessage = "Drop a photo or a folder to read the light."
    }

    /// Remove a photo from the strip for this session, and forget any edit it had. The file itself
    /// is never touched — this is about clearing the working set, not deleting someone's work.
    // MARK: Removing frames — from the working set, or from the disk

    /// Frames awaiting a confirmed trash. Non-empty puts the confirmation in front of the user.
    var pendingTrash: [URL] = []

    /// Ask to move frames to the Trash. Nothing happens until `confirmTrash` runs.
    func requestTrash(_ urls: [URL]) {
        let targets = urls.isEmpty ? [] : urls
        guard !targets.isEmpty else { return }
        pendingTrash = targets
    }

    /// What the confirmation says. Names the file when there is one, counts them when there are
    /// several — "Move 14 photos to the Trash" is a different decision from "move this one".
    var trashPrompt: String {
        pendingTrash.count == 1
            ? "Move “\(pendingTrash[0].lastPathComponent)” to the Trash?"
            : "Move \(pendingTrash.count) photos to the Trash?"
    }

    /// **Move to the Trash. Never unlink.**
    ///
    /// This is the only thing in Kelvin that touches an original, and it exists because culling a
    /// shoot by deletion is how photographers actually work — the scan finds forty frames where
    /// nothing came out sharp and they want them gone, not hidden.
    ///
    /// `trashItem` and not `removeItem`, and the difference is the whole design. Non-negotiable #3
    /// says the original is never written to; deleting one is a bigger departure than writing to it,
    /// so the only version of this worth shipping is the recoverable one. The Finder shows them, ⌘Z
    /// in the Finder puts them back, and the word "Trash" in the button says exactly that.
    ///
    /// **The edits are deliberately NOT deleted.** A trashed photo can be put back, and someone who
    /// restores a frame should find their work on it intact. Orphaned sidecars cost a few kilobytes;
    /// destroying an afternoon's editing because a file went to the Trash costs the afternoon.
    func confirmTrash() {
        let targets = pendingTrash
        pendingTrash = []
        guard !targets.isEmpty else { return }

        var trashed = 0
        var failures: [String] = []
        for url in targets {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashed += 1
                // Out of the working set too, or the strip keeps drawing a frame that is gone.
                dismissedURLs.insert(url)
                editedURLs.remove(url)
                selectedPhotos.remove(url)
                sessions.removeValue(forKey: url)
                sessionOrder.removeAll { $0 == url }
                folderPhotos.removeAll { $0 == url }
            } catch {
                failures.append(url.lastPathComponent)
            }
        }

        // If the open photo went with them, move to something still here rather than leaving the
        // canvas showing a file that no longer exists.
        if let open = imageURL, targets.contains(open) {
            if let next = folderPhotos.first {
                Task { await openPhoto(next) }
            } else {
                closeCurrentPhoto()
            }
        }

        if failures.isEmpty {
            statusMessage = "Moved \(trashed) photo\(trashed == 1 ? "" : "s") to the Trash — "
                + "recover them there if you change your mind"
        } else {
            statusMessage = "Moved \(trashed) to the Trash · \(failures.count) could not be moved "
                + "(\(failures.prefix(3).joined(separator: ", ")))"
        }
    }

    func dismiss(_ url: URL) {
        dismissedURLs.insert(url)      // survives the folder re-scan that happens on every open
        // THE SIDECAR STAYS. This called `EditStore.remove(for:)`, while the tooltip said "Remove
        // from this session" and this method's own doc comment said "The file itself is never
        // touched — this is about clearing the working set, not deleting someone's work." It was
        // deleting the work: hide a frame you had already edited and the edit was gone for good,
        // with nothing named delete anywhere near the click.
        //
        // Dismissing is about what is IN FRONT OF YOU. Un-dismiss the frame, or open it directly,
        // and the edit is still there — which is what "session" means.
        editedURLs.remove(url)
        sessions.removeValue(forKey: url)
        sessionOrder.removeAll { $0 == url }
        folderPhotos.removeAll { $0 == url }
        if url == imageURL {
            // Forget what is in memory BEFORE moving on, or the stash on the way to the next photo
            // writes this frame's session and sidecar straight back after they were just removed.
            loadedURL = nil
            original = nil; preview.active = nil
            if let next = folderPhotos.first {
                Task { await openPhoto(next) }
            } else {
                closeCurrentPhoto()
            }
        }
    }

    /// Switch photos from the filmstrip: stash what you were doing, then restore or load fresh.
    func openPhoto(_ url: URL) async {
        // `|| loadedURL != url` so a photo whose load failed can be retried. Without it, a transient
        // failure left `imageURL` set and this guard then refused every attempt at the same file.
        // It used to read `proxyCI == nil`, which stopped being true after the FIRST photo loaded:
        // a failed decode leaves the previous photo's proxy in place, so the retry was refused.
        guard url != imageURL || loadedURL != url else { return }
        stashCurrentSession()
        if let cached = sessions[url] {
            // The cached path never reaches `loadPhoto`, so the shoot-change housekeeping that
            // lives there has to happen here too: a halted (or still-sweeping) read queue from
            // folder A must not govern folder B — an audit found a 400-frame sweep still burning
            // GPU under another folder's cached frames, with the old folder's counts in the
            // toolbar. Same folder, nothing changes.
            //
            // `restore` first, so `enterShoot`'s `imageURL == url` contract holds and the strip is
            // never re-listed for a photograph the user has already left. The read-ahead reset that
            // used to be spelled out here now lives inside `enterShoot`'s folder-change block,
            // together with the rest of the housekeeping it was separated from.
            let folder = url.deletingLastPathComponent()
            restore(cached)
            sessionOrder.removeAll { $0 == url }; sessionOrder.append(url)
            if shootLookFolder != folder { await enterShoot(around: url) }
            // The anchor still moved — the neighborhood re-seeds around the frame now on screen.
            seedNeighborhoodRead()
            return
        }
        await loadPhoto(from: url)
    }

    /// Arrive in the shoot a photograph belongs to: list it, sort it, and reset everything that
    /// names one folder. Returns false if the photograph was superseded while the listing was in
    /// flight, in which case the caller must abandon the load.
    ///
    /// BOTH arrival paths go through this, and that is the point. When only `loadPhoto` did it, a
    /// cached-session hop into a different folder left the strip listing the old shoot, the shoot
    /// look and its style belonging to the old shoot, and the selection and export label still
    /// naming it — so Apply and Export edited operated on a folder the user had left.
    @discardableResult
    func enterShoot(around url: URL) async -> Bool {
        // `includeFolderOnOpen` off means exactly this photograph and nothing else. The strip
        // disappears (it only draws above one photo), which also takes the arrow keys, culling and
        // Batch apply with it — that is the deal, and it is the user's to make.
        // The listing goes off the main actor for the reason `open` documents: it is a `readdir`
        // plus a stat per entry, and on a share that is the first place the window can freeze.
        let siblings: [URL]
        if includeFolderOnOpen {
            let listed = await Offload.run(.io) {
                PhotoBrowser.siblings(of: url)
            }
            siblings = listed.filter { !dismissedURLs.contains($0) || $0 == url }
        } else {
            siblings = [url]
        }
        // The photograph may have been superseded while the listing was in flight — arrowing through
        // a shoot faster than a share can answer is exactly when that happens. Same contract as
        // every other `imageURL == url` guard in this file.
        guard imageURL == url else { return false }
        folderPhotos = PhotoOrder.sorted(siblings, by: photoSort,
                                         reversed: photoSortReversed, captureDates: captureIndex.dates)
        // THE REST OF THE FOLDER IS NOT READ UNTIL YOU ASK TO SEE IT.
        //
        // Reported as "it automatically opens every single photo in the folder", and that was
        // fair. Listing the directory is one cheap readdir, but everything after it was per-file
        // and ran unconditionally: an EXIF header read for every sibling, a sidecar existence
        // check for every sibling, a flag lookup for every sibling. Open one frame in a
        // 437-photo shoot and that is some thirteen hundred file operations nobody asked for,
        // for a strip that is folded shut.
        //
        // So the enrichment waits for the strip. Folded, opening a photo touches that photo.
        // Unfolded — which is what opening a FOLDER means — it runs immediately, because then
        // the shoot is the thing you asked for.
        loadFolderDetailIfVisible(for: url.deletingLastPathComponent(), photos: siblings)
        // The shoot's look, before the candidates are built — `buildCandidates` needs it to know
        // which style to open this frame in. One small JSON read, and only when the folder changes.
        let folder = url.deletingLastPathComponent()
        // Leaving the shoot ends the read-ahead with it: those seconds belong to the folder someone
        // is working on, not to one they have walked away from. Reset rather than halt — the new
        // folder is allowed to read its own neighborhood.
        if shootLookFolder != folder {
            selectedPhotos = []; selectionAnchor = nil
            resetReadAhead()
            // The export label names ONE shoot. Carrying "Lake Como" into the next folder is how a
            // Reykjavik wedding gets delivered labelled Lake Como — a mistake nobody would catch
            // until a client did.
            exportLabel = ""
            // Same shape of mistake, worse payload: an "Include location" ticked for one shoot
            // must not still be ticked when a different shoot gets texted to someone else.
            shareIncludeLocation = false
        }
        loadShootLook(for: folder)
        return true
    }

    /// What one `stat` off the main actor found at a path, so `open` can decide what to do without
    /// touching the filesystem itself. See the note in `open`.
    private enum OpenTarget: Sendable {
        case missing
        case file
        /// The frame to open, already sorted by filename. Nil means a folder with nothing readable.
        case folder(first: URL?)
    }

    /// The single way a photo gets into Kelvin, whatever the source — the Open panel, ⌘O, a drop,
    /// or the filmstrip. Everything funnels here so opening behaves identically in every case:
    /// a folder opens its first frame, an already-open photo's edit is stashed rather than lost,
    /// and anything unreadable says so instead of failing silently.
    func open(_ url: URL) async {
        // OFF THE MAIN ACTOR, ALL OF IT. `AppState` is `@MainActor`, so the `stat` and the directory
        // listing below used to run on the main thread. On an internal SSD that is free; on a share
        // that has gone to sleep or lost its route, a single `stat` blocks in the kernel for as long
        // as the mount's timeout — tens of seconds — and because it is the main thread the window
        // cannot paint and there is no way to cancel. That is the beachball people reported when
        // opening a photograph from a NAS, and it happened before Kelvin had read a single byte of
        // the file.
        let probe = await Offload.run(.io) { () -> OpenTarget in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                return .missing
            }
            guard isDirectory.boolValue else { return .file }
            // The directory listing belongs in here too. One `readdir` is cheap in principle, but
            // over SMB it is a round trip plus a stat storm for the extension filter.
            let files = (try? BatchApply.imageFiles(in: url))
                .map { PhotoOrder.sorted($0, by: .filename) } ?? []
            return .folder(first: files.first)
        }

        switch probe {
        case .missing:
            statusMessage = "That file isn't there any more."
            return
        case .folder(let first):
            // Dragging a shoot folder in is a natural thing to try; open the first frame and let
            // the filmstrip carry the rest.
            guard let first else {
                statusMessage = "No photos \(Branding.displayName) can read in \(url.lastPathComponent)."
                return
            }
            // Opening a folder is an explicit request for the shoot, so the strip starts open.
            // (First frame by filename, not capture time — picking by time would mean reading
            // every EXIF header before the first photo could appear. Once the dates land the strip
            // re-sorts around whichever frame is open, which costs nothing.)
            FilmstripFold.applyOpenIntent(openedFolder: true)
            await openPhoto(first)
            return
        case .file:
            break       // handled below
        }
        guard BatchApply.imageExtensions.contains(url.pathExtension.lowercased()) else {
            statusMessage = "\(Branding.displayName) can't read .\(url.pathExtension) files."
            return
        }
        // One file was asked for, so one file is what takes over the screen. The rest of the folder
        // is still listed and one click away — it just does not arrive uninvited.
        FilmstripFold.applyOpenIntent(openedFolder: false)
        await openPhoto(url)
    }

    /// Resolve a drag-and-drop payload to a file and open it. Takes the first item that resolves,
    /// so dragging a selection of several frames opens one rather than doing nothing.
    func openDropped(_ providers: [NSItemProvider]) async {
        for provider in providers {
            guard provider.canLoadObject(ofClass: URL.self) else { continue }
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    continuation.resume(returning: url)
                }
            }
            if let url {
                await open(url)
                return
            }
        }
        statusMessage = "Couldn't read what was dropped."
    }

    /// The Open panel, behind both File ▸ Open… (⌘O) and the empty state's button.
    func chooseAndOpen() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .rawImage]
        panel.allowsMultipleSelection = false
        // Choosing a folder opens the shoot — the same thing dropping one does.
        panel.canChooseDirectories = true
        panel.prompt = "Open"
        // Reported as confusing, and fairly: the button said "choose a photo" while the panel
        // quietly accepted folders and opening one frame listed its neighbours in the strip. The
        // behaviour is deliberate — a shoot is the unit of work — but nothing said so, which made
        // it read as the app doing something it had not been asked to do.
        panel.message = "Open one photo, or a folder to work through a whole shoot."
        // The checkbox that makes the folder listing a decision rather than a surprise.
        // AppKit, not SwiftUI — see PanelAccessories. A hosting view inside a modal panel renders
        // once and then stops updating, so the checkbox looked stuck while the preference behind it
        // flipped on every click.
        panel.accessoryView = PanelAccessories.openOptions(self)
        panel.isAccessoryViewDisclosed = true
        if panel.runModal() == .OK, let url = panel.url {
            Task { await open(url) }
        }
    }

    /// "· 9 more in this folder", or nothing when there are none and nothing when the folder was not
    /// listed at all.
    ///
    /// The other half of the reported confusion: a folder appearing in the strip was a surprise
    /// because nothing ever said it had happened. Saying it costs one clause and removes the
    /// surprise entirely — and when the count is zero or the setting is off, it says nothing, so it
    /// never becomes noise.
    var statusNote: String {
        let others = folderPhotos.count - 1
        guard includeFolderOnOpen, others > 0 else { return networkNote }
        return " · \(others) more \(others == 1 ? "photo" : "photos") in this folder" + networkNote
    }

    /// Whether the open photograph lives on a share. Read from a stored flag rather than asked per
    /// view update — `StorageVolume.isNetwork` is a syscall on first sight of a volume, and this is
    /// on the path that draws the footer.
    private(set) var onNetworkVolume = false

    /// Said once a shoot is open, and only when it is somewhere slow.
    ///
    /// The first read of a frame from a NAS is genuinely slower and there is nothing to be done about
    /// the physics of it. What was wrong before was the silence: identical messages for a local disk
    /// and a share meant the only available reading of a slow open was that the app was broken.
    /// Everything cached is cached, so this describes the first read and says so.
    private var networkNote: String {
        onNetworkVolume ? " · on a network volume, so the first read of each frame is slower" : ""
    }

    func loadPhoto(from url: URL) async {
        Self.latestRequest.set(url)
        let openedAt = Date()
        Self.lifecycle.notice("open \(url.lastPathComponent, privacy: .public)")
        isProcessing = true
        statusMessage = "Decoding…"
        // Keep whatever you were working on before this photo takes over.
        if loadedURL != nil, loadedURL != url { stashCurrentSession() }
        // AND THEN LET GO OF IT. Reported as "it tries to apply settings from the old pic, and the
        // preview stays on the previous one".
        //
        // Everything derived from a photograph — the recipe, the candidates, the rendered preview,
        // the craft flags, the masks measured on its proxy — used to survive until the NEW
        // photograph's equivalents replaced it, several seconds later. In between, the sliders held
        // the previous frame's values, the footer showed its colour temperature, and the canvas
        // showed its pixels, all under the new photo's name. Anything the user touched in that
        // window applied the old frame's numbers to the new frame.
        //
        // Stashed first, so nothing is lost — this only clears what has just been saved.
        if loadedURL != url { clearPerPhotoState() }
        imageURL = url
        guard await enterShoot(around: url) else { return }
        // IN iCLOUD, NOT ON THIS MAC. An evicted original is a 40-second download before any of
        // it can be read — the EXIF header below included — so it comes down FIRST, on its own
        // lane, and says so. Left to happen inside the first read, it held whichever lane that
        // read was on for the whole download, and the canvas said "Decoding…" throughout. See
        // `CloudFile`.
        if await Offload.run(.io, priority: .veryHigh, { CloudFile.isEvicted(url) }) {
            statusMessage = "Downloading from iCloud…"
            Self.lifecycle.notice("downloading \(url.lastPathComponent, privacy: .public) from iCloud")
            do {
                try await Offload.run(.fetch, priority: .veryHigh) { try CloudFile.materialise(url) }
            } catch {
                guard imageURL == url else { return }
                statusMessage = "Couldn't read that photo — \(error.localizedDescription)"
                loadFailure = "Couldn't read this photo. \(error.localizedDescription)"
                isProcessing = false
                return
            }
            guard imageURL == url else { return }
            statusMessage = "Decoding…"
        }
        // An EXIF header read, off the main actor and through the cache. It is one file open, which
        // is nothing locally and a round trip on a share — and it sat on the main thread in front of
        // the decode, so the window could not even paint the new filename until it came back.
        let opened = await Offload.run(.io, priority: .veryHigh) {
            // Both answers come out of the same trip to the filesystem, and neither belongs on the
            // main thread. `isNetwork` is one `statfs` and cached per volume after the first frame.
            (capture: MediaCache.shared.captureInfo(for: url), onNetwork: StorageVolume.isNetwork(url),
             // `ExifReader.iso` rather than `capture.iso`: it is the reader the export path
             // (`adaptedRecipe`) uses, and the canvas and the export must build the same recipe.
             // It opens the original too, which is why it rides this trip and not the main thread.
             iso: ExifReader.iso(url: url))
        }
        guard imageURL == url else { return }
        capture = opened.capture
        onNetworkVolume = opened.onNetwork
        // The open frame's own place, resolved immediately. The folder-wide pass only runs when the
        // strip is unfolded, so opening a single photograph found the coordinate and never asked
        // what it was called — the one case most likely to be someone's first look at the feature.
        if let here = capture.location {
            PlaceNames.shared.resolve(here)
            PlaceMaps.shared.fetch(here)
        }
        userMasks = []; paintingMaskId = nil; tappingMaskId = nil; selectedMask = nil; pickingInstance = false   // hand-drawn masks are per-photo
        // The subjects belong to the photograph, so they go out with it. Left standing,
        // the list would offer the last photo's people while this one decoded.
        subjectInstances = []; highlightedInstanceId = nil
        zoom = 1; pan = .zero
        // FIRST PAINT FROM THE CAMERA'S OWN PREVIEW, while Apple's decode runs. A 60 MP RAW is a
        // second or more to decode and the canvas used to show nothing for all of it; the JPEG the
        // camera embedded is tens of milliseconds away and is the same photograph, if not the same
        // rendering of it. It goes into `original` — what the canvas shows until the first live
        // render lands — and the real decode replaces it the moment it arrives. Nothing downstream
        // measures or keeps it: `measurementProxy` documents why the camera's colour is not ours.
        Task { [weak self] in
            let quick = await Offload.run(.render, qos: .userInteractive) { () -> CGImage? in
                guard let ci = PerceptionProxy.measurementProxy(url, maxEdge: 1200) else { return nil }
                return Self.sharedContext.createCGImage(ci, from: ci.extent)
            }
            guard let self, let quick, self.imageURL == url, self.original == nil else { return }
            self.original = TaggedPreview(url: url, image: NSImage(cgImage: quick, size: .zero))
        }
        do {
            // DECODE OFF THE MAIN THREAD. Decoding a 60 MP RAW, materialising the proxy and
            // SHA-256-ing a 60 MB file together take many seconds; run on the main thread they
            // block every frame, so the window could not paint and the app looked dead on exactly
            // the files it exists to edit.
            //
            // ON THE DECODE LANE, AT THE HEAD OF IT. This is the photograph somebody is waiting
            // for; a read-ahead decode queued on the same lane yields its place. See `Offload`.
            let decoded = try await Offload.run(.decode, priority: .veryHigh) { () throws -> DecodedPhoto in
                guard Self.latestRequest.isCurrent(url) else { throw CancellationError() }
                let fullRes = try ImageDecoder.decode(url: url)

                // The model wants a small 768px proxy (non-negotiable #4); the EDIT proxy is a bit
                // larger so zooming shows more detail, but not so large that live rendering slows
                // down (1200px balances zoom detail against snappy sliders). Masks build from it,
                // so they stay aligned when zoomed.
                //
                // THE SMALL ONE IS DERIVED FROM THE LARGE ONE, and that is worth ~900 ms of every
                // RAW open. Both used to be built from the 60 MP decode: for RAW `fromFile` refuses
                // (it would hand back the camera's own JPEG and throw away Apple's decode — see
                // `PerceptionProxy.fromFile`), so each was a full Lanczos pass over 60 megapixels,
                // measured at 1326 ms and 937 ms. Going 1200 -> 768 instead costs almost nothing.
                //
                // It is a two-step resample rather than a one-step, so the pixels are not identical
                // — and every recipe number is measured on this image, which is exactly the sort of
                // silent change this codebase has been bitten by before. So it was measured rather
                // than assumed, with `kelvin-cli proxy-compare` over 79 real frames (60 MP Sony
                // RAWs and studio JPEGs): worst mean-luma difference 0.001, and the engine produced
                // an **identical recipe on 78 of 79** — the one exception differing by 0.01 EV,
                // which is a hundredth of a stop and below the recipe's own rounding.
                //
                // MATERIALISE the edit proxy. `downsample` returns a *lazy* CIImage — a filter
                // graph over the full-resolution original — so every later measurement (mask
                // coverage, subject luma, dust scan, histogram) silently re-renders all 60
                // megapixels again. Rendering once here means everything downstream works on real
                // 1200 px pixels.
                //
                // Better still, for anything that is not RAW, is never to decode the full frame:
                // ImageIO can decode a JPEG straight to the size we want. Profiled on a 9504×6336
                // frame, the proxy went 2017 ms -> 120 ms, which was the single largest cost in
                // opening a photo. RAW keeps the real decode — see `PerceptionProxy.fromFile` for
                // why taking the camera's embedded preview would be wrong rather than merely
                // faster.
                // `proxies(for:decoded:)` — the one route every path builds its images by. The
                // measurement proxy is derived from the edit proxy and materialised, like it: left
                // lazy, every measurement downstream would re-run the 1200 px scale.
                let (proxy, perceptionProxy) = Self.proxies(for: url, decoded: fullRes)
                let preview = Self.decodeContext.createCGImage(proxy, from: proxy.extent)
                    .map { NSImage(cgImage: $0, size: NSZeroSize) }
                return DecodedPhoto(fullRes: fullRes, perceptionProxy: perceptionProxy,
                                    proxy: proxy, originalPreview: preview)
            }
            guard imageURL == url else { return }
            Self.lifecycle.notice("decoded \(url.lastPathComponent, privacy: .public) in \(Int(Date().timeIntervalSince(openedAt) * 1000)) ms")

            // The decode has landed, so these images now belong to `url` — and `loadedURL` moves
            // with them, in the same breath, never before.
            self.fullResCI = decoded.fullRes
            self.proxyCI = decoded.proxy
            // THE CONTENT HASH NO LONGER HOLDS UP THE PICTURE.
            //
            // It used to be computed inside the decode above, which meant every byte of the file was
            // read and hashed before anything appeared on screen. For a 60 MP RAW on a share that is
            // a 60 MB transfer standing in front of a proxy that needs a fraction of it — and it
            // bought a provenance string that nothing on the way to showing a photograph reads.
            //
            // It is wanted by `currentSavedEdit` and `recordCurrentPick`, both of which are reached
            // by someone moving a slider or choosing a candidate — long after this lands. Cleared
            // first so a stale hash can never be stamped onto the new frame's edit in the gap.
            self.imageId = ""
            self.hashTask?.cancel()
            self.hashTask = Task { [weak self] in
                // On the scan lane so a burst of hashes never queues in front of an open's EXIF
                // read (see `Offload.Lane.io`) — but at the front of that lane, because a save
                // waits on this and a focus scan can hold the lane for seconds.
                let id = await Offload.run(.scan, qos: .utility, priority: .veryHigh) {
                    MediaCache.shared.imageId(for: url)
                }
                guard let self, let id, self.imageURL == url else { return }
                self.imageId = id
            }
            self.loadedURL = url
            self.perPhotoStateIsCleared = false
            // The untouched original, for the before/after compare.
            self.original = decoded.originalPreview.map { TaggedPreview(url: url, image: $0) }
            let perceptionProxy = decoded.perceptionProxy
            let proxy = decoded.proxy

            // Apple's Vision framework reads the 768 px proxy (D27) — a tenth of a second, with
            // nothing to load first, which is why the first read of a session no longer needs a
            // sentence of its own. If it cannot run, fall back to a conservative read so the app
            // still produces candidates from the measured statistics.
            statusMessage = "Reading the scene…"
            let perceptionRead: Perception
            let storeModel = perceptionProvider.activeModelID
            if let cached = await Offload.run(.io, priority: .veryHigh, {
                PerceptionStore.load(for: url, modelId: storeModel)
            }) {
                // ALREADY READ, IN AN EARLIER SESSION. A read is a pure function of the pixels, so
                // this is the same answer the model would spend six seconds producing again.
                perceptionRead = cached
                await rememberPerception(cached, for: url)
                statusMessage = "Already read — reusing it"
            } else if let shared = await reusablePerception(for: url) {
                // Same picture, same answer. See `reusablePerception`.
                perceptionRead = shared
                statusMessage = "Same scene as a frame already read — reusing it"
            } else {
                // ONE read in flight, ever. The provider is an actor, so reads queue — and a read
                // for a photograph the user has already arrowed away from would still burn its
                // seconds of generation ahead of the frame on screen. Cancelling the previous
                // task makes the abandoned read throw at the actor's door instead of running.
                perceiveTask?.cancel()
                // The read-ahead loop may be holding the model MID-GENERATION — up to five
                // seconds this click would otherwise queue behind. The provider checks
                // cancellation between tokens, so this takes the model back now; the loop
                // catches it, re-enqueues that frame, and waits for this load to finish.
                backgroundReadTask?.cancel()
                let job = Task { [perceptionProvider] in
                    try await perceptionProvider.perceive(perceptionProxy)
                }
                perceiveTask = job
                do {
                    perceptionRead = try await job.value
                    await rememberPerception(perceptionRead, for: url)
                    // Kept, so no later session and no export pays for this read again.
                    PerceptionStore.save(perceptionRead, for: url,
                                         modelId: perceptionProvider.activeModelID)
                } catch is CancellationError {
                    // A newer photo superseded this one mid-read. Its own load owns the window
                    // now — same contract as every `imageURL == url` guard in this function.
                    return
                } catch {
                    perceptionRead = Self.conservativeRead
                    statusMessage = "Couldn't read the scene — using a conservative read"
                }
            }
            guard imageURL == url else { return }
            self.perception = perceptionRead
            Self.lifecycle.notice("perceived \(url.lastPathComponent, privacy: .public) at \(Int(Date().timeIntervalSince(openedAt) * 1000)) ms — \(self.statusMessage, privacy: .public)")

            statusMessage = "Measuring…"
            // Also off the main thread: the statistics pass, Vision's person/sky segmentation and
            // the dust scan each render the proxy, and together they were the second-biggest block
            // on the main thread after decode.
            // ...and partly CONCURRENTLY. These passes take no input from each other and ran one
            // after another for 973–1058 ms, dominated by subject instances (631–746 ms) with
            // everything else waiting behind it for no reason.
            //
            // BUT THE VISION PASSES MUST STAY SERIAL WITH EACH OTHER. Running all four at once
            // crashed the app: EXC_BAD_ACCESS in `objc_release` inside Vision's own
            // `VNGenerateSemanticSegmentationCompoundRequest detectorTypeForSemanticSegmentationRequest`,
            // on Vision's request queue. `LocalMasks.measure` and `SubjectInstances.detect` both
            // perform person segmentation, and Vision over-releases something while resolving
            // which detector to use for two of those at once. It is a race, so it is intermittent
            // — reproduced at 2 crashes in 6 runs through the CLI's `bench-load --only par`, which
            // is exactly the sort of failure that reaches a user and not a test.
            //
            // The focus measure touches no Vision at all (a Laplacian), so it still overlaps the
            // Vision block for free. The win drops from ~28% to ~15%. A quarter of a second is
            // not worth a segfault.
            // The image every recipe decision is measured on. Named, because the difference between
            // this and `proxy` is load-bearing — see the block below.
            let measureOn = perceptionProxy
            let measureInputs = MeasureInputs(proxy: proxy, measureOn: measureOn)
            let measurement = try await Task.detached(priority: .userInitiated) { () throws -> MeasuredPhoto in
                // Two lanes, AWAITED from this task rather than run on it: the focus read is Core
                // Image and overlaps; everything that touches Vision goes through the serial vision
                // lane. Neither holds a cooperative thread while it works — see `Offload`.
                async let focus = Offload.run(.render) { FocusMeasure.read(measureInputs.proxy) }

                // MEASURED ON THE PERCEPTION PROXY, NOT THE EDIT PROXY — and this is the whole
                // point of the change, not an optimisation.
                //
                // `adaptedRecipe` measures here, at 768 px. This measured at 1200 px. Both then
                // applied the same curation rule to different numbers, so the canvas and the
                // export could resolve a shoot's style to DIFFERENT CANDIDATES for the same
                // photograph — measured on 15 real 60 MP frames, 1 in 15 at ΔE 4.54, plainly
                // visible. The mechanism is a hard-threshold straddle rather than anything subtle:
                // on `_DSC3937.ARW`, `subjectLuma` differed by 0.007 between the two sizes, which
                // moved Dramatic's aesthetic score from 0.572 to 0.523 across a `qualityFloor` of
                // 0.55, and the curator dropped a style on one side and kept it on the other.
                //
                // Neither size was "right" — 0.572 and 0.523 straddle the line by coin-flip — so
                // the fix is one measurement, not a better one. 768 wins because it is what export
                // must use anyway (it has no edit proxy) and it is 41% of the pixel work.
                //
                // `focus` and `instances` deliberately stay on the 1200 px edit proxy: neither
                // feeds a recipe or a curation decision. They are the strip's triage and the
                // click-to-mask targets, and they want the finer image.
                let rest = try await Offload.run(.vision) { () throws -> MeasuredSansFocus in
                    guard Self.latestRequest.isCurrent(url) else { throw CancellationError() }
                    let sampleBytes = try ImageMetrics.sample(measureInputs.measureOn)
                    let stats = ImageStatistics.compute(from: sampleBytes)
                    // Serial, deliberately. Do not turn these into `async let`.
                    // The masks the camera stored in the file, where it did (`CameraMattes`).
                    let masks = LocalMasks.measure(in: measureInputs.measureOn,
                                                   mattes: CameraMattes.read(from: url))
                    let instances = SubjectInstances.detect(in: measureInputs.proxy)
                    // Free while the switch is off (nil, no render); on the lane when it is on,
                    // because `read` renders — D21's rule.
                    let engineFocus = FocusMeasure.engineReading(for: measureInputs.measureOn)
                    return MeasuredSansFocus(stats: stats, masks: masks, instances: instances,
                                             engineFocus: engineFocus)
                }
                return await MeasuredPhoto(stats: rest.stats, masks: rest.masks,
                                           focus: focus, instances: rest.instances,
                                           engineFocus: rest.engineFocus)
            }.value

            guard imageURL == url else { return }

            let stats = measurement.stats
            self.subjectInstances = measurement.instances
            // Each instance's bitmap goes in under its own id, so a mask naming that instance
            // renders it. `LocalMasks`' merged "subject"/"sky" stay alongside — the engine's
            // automatic local edits still use those.
            //
            // The subject/sky masks are measured at 768 and RENDERED at 1200, so they are scaled
            // onto the edit proxy here. That loses nothing real: `SubjectMask` gets a fixed-size
            // buffer back from Vision whatever it is handed, and `SkyMask` classifies on a 160-px
            // grid, so both were already being scaled up to whatever extent was asked for. The
            // instance masks come from the edit proxy and are already at its extent.
            self.proxyMaskBitmaps = measurement.masks.bitmaps
                .mapValues { Self.scaleMask($0, to: proxy.extent) }
                .merging(measurement.instances.reduce(into: [:]) { $0[$1.id] = $1.mask }) { a, _ in a }
            self.localMeasure = measurement.masks.summary
            // NOT scaled: the candidates are scored on the 768 px image these were measured on, so
            // that the score the curator sees is the score the export's curator sees.
            let proxyMasks = measurement.masks.bitmaps

            self.focus[url] = measurement.focus

            statusMessage = "Composing candidates…"
            // THE HARNESS'S OWN COMPOSITION. This stage used to be a hand copy of
            // `ShippedCandidates.compose` — generate, render the eight styles two at a time, one
            // face pass, score, curate — kept in step by reading; the audit found four such copies,
            // already drifting. Now the canvas hands `compose` what it has already measured (the
            // proxy, its statistics, the masks, the focus read) and asks for the canvas's way of
            // running it: two renders at once, a style that cannot be measured skipped rather than
            // fatal, and a stop the moment this photograph stops being the one on screen. Options
            // change how the stage runs and never what it decides (`ComposeOptionsTests`), so what
            // you are offered here is, by construction, what the corpus measures.
            let wanted = effectiveStyle(for: url)
            let premeasured = ShippedCandidates.Premeasured(
                measuredOn: measureOn, statistics: stats, masks: measurement.masks,
                focus: measurement.engineFocus)
            let perceptionForCompose = perceptionRead
            let isoForCompose = opened.iso
            let composeOptions = ShippedCandidates.Options(
                width: 2, skipUnmeasurable: true, isCurrent: { Self.latestRequest.isCurrent(url) })
            let built = try? await Offload.run(.render, qos: .userInitiated) { () throws -> CanvasComposition in
                let c = try ShippedCandidates.compose(
                    for: premeasured.measuredOn, perception: perceptionForCompose, iso: isoForCompose,
                    requestedStyleID: wanted, premeasured: premeasured, options: composeOptions)
                // Thumbnails for the styles the picker will show, rendered on this lane.
                var previews: [String: CGImage] = [:]
                for candidate in c.all where c.curatedStyleIDs.contains(candidate.styleID) {
                    previews[candidate.styleID] = Self.sharedContext.createCGImage(
                        candidate.preview, from: candidate.preview.extent)
                }
                return CanvasComposition(composition: c, previews: previews)
            }
            guard imageURL == url else { return }
            guard let built else {
                statusMessage = "Couldn't compose looks for this photo"
                isProcessing = false
                return
            }
            let composition = built.composition
            Self.lifecycle.notice("candidates for \(url.lastPathComponent, privacy: .public) at \(Int(Date().timeIntervalSince(openedAt) * 1000)) ms — \(composition.all.count) scored")
            let previews = built.previews.mapValues { NSImage(cgImage: $0, size: .zero) }
            let recipes = composition.all.map(\.recipe)
            let curated = composition.curated
            let naturalRecipe = recipes.first { $0.id == CandidateStyle.natural.id }
                ?? curated.first?.recipe ?? .neutral
            // Named from the read's closed vocabulary, never its free-text label — see
            // `CandidateDescription.subjectNoun`.
            let subjectNoun = CandidateDescription.subjectNoun(for: perceptionForCompose.subject)
            self.candidates = curated.compactMap { item in
                let key = item.recipe.id ?? ""
                guard let image = previews[key] else { return nil }
                return CandidateViewModel(
                    id: key,
                    label: item.recipe.label ?? key,
                    baseRecipe: item.recipe,
                    previewImage: image,
                    summary: CandidateDescription.sentence(for: item.recipe, relativeTo: naturalRecipe,
                                                           subject: subjectNoun))
            }
            // THE SHOOT'S CARRIED ADJUSTMENTS, solved on THIS frame (D30) — onto the candidate the
            // frame opens in under the shoot's look, and only when nobody has edited it by hand (a
            // hand edit outranks the whole shoot record, D13). Solved into the candidate itself, so
            // "the candidate as the app put it up" includes them and opening a frame never reads as
            // an edit; the style's own recipe is kept for the next hero measurement.
            var carriedFinishOnOpen = false
            let openingUnderShoot = composition.honouredRequest
                ? composition.chosen?.recipe.id : (wanted != nil ? self.candidates.first?.id : nil)
            if let openingUnderShoot, let intent = effectiveIntent(for: url),
               let index = self.candidates.firstIndex(where: { $0.id == openingUnderShoot }),
               EditStore.load(for: url) == nil {
                let style = self.candidates[index].baseRecipe
                let finish = effectiveLook(for: url)
                let job = MatchJob(proxy: premeasured.measuredOn, masks: proxyMasks, style: style)
                let solved = await Offload.run(.render, qos: .userInitiated) { () -> MatchResult in
                    let matched = ResultMatch.apply(intent, to: job.style, proxy: job.proxy,
                                                    maskBitmaps: job.masks,
                                                    finishing: { finish?.applied(to: $0) ?? $0 })
                    let preview = Renderer.render(job.proxy, with: matched, maskBitmaps: job.masks)
                    return MatchResult(recipe: matched,
                                       preview: Self.sharedContext.createCGImage(preview, from: preview.extent))
                }
                guard imageURL == url else { return }
                if solved.recipe != style {
                    let old = self.candidates[index]
                    var matched = CandidateViewModel(
                        id: old.id, label: old.label, baseRecipe: solved.recipe,
                        previewImage: solved.preview.map { NSImage(cgImage: $0, size: .zero) } ?? old.previewImage,
                        summary: old.summary)
                    matched.unmatchedRecipe = style
                    self.candidates[index] = matched
                    carriedFinishOnOpen = true
                }
            }
            let models = self.candidates
            // This is what makes applying a look to a folder mean anything: the style was chosen
            // once, and every frame resolves it against its own histogram, its own scene reading and
            // its own masks — which is exactly what `candidates` already are, one per style, built
            // from THIS photograph. So honouring the shoot look is choosing among them, not
            // replaying somebody else's numbers.
            let resolved = models.first { $0.id == composition.chosen?.recipe.id }
            let shootStyle = composition.honouredRequest ? resolved : nil
            // The measurement's choice, only when it was actually taken: nothing else had a claim,
            // the rule fired, and its style survived curation. Kept apart from `shootStyle`
            // because the two owe the user different sentences.
            let ruleStyle = composition.openedByMeasurement ? resolved : nil
            if let shootStyle { selectCandidate(id: shootStyle.id) }
            else if let ruleStyle { selectCandidate(id: ruleStyle.id) }
            else if let first = models.first { selectCandidate(id: first.id) }

            // If this photo was edited in an earlier session, put that work back rather than
            // handing back a fresh candidate and quietly losing it.
            //
            // A HAND-MADE EDIT OUTRANKS THE SHOOT'S LOOK, always — it is applied last and it is the
            // one thing in this app that is not a guess. See `ShootLook`.
            if let saved = EditStore.load(for: url) {
                apply(saved)
                editedURLs.insert(url)
                statusMessage = "Ready · restored your edit from \(Self.friendlyDate(saved.savedAt))\(statusNote)"
            } else if let shootStyle {
                // Names the creative look too when one was carried — `selectCandidate` put it up
                // with the style — so "Soft" is never said over a frame showing Soft + Portrait film.
                let carried = effectiveLook(for: url)?.id
                statusMessage = "Ready · \(ShootLook.choiceLabel(style: shootStyle.label, look: carried)), "
                    + "adapted to this frame from the shoot's look"
                    + (carriedFinishOnOpen ? ", with the adjustments from \(shootLook?.intentSource ?? "the hero frame") matched here" : "")
                    + statusNote
            } else if let wanted, let style = CandidateStyle.all.first(where: { $0.id == wanted }) {
                // Say so rather than quietly showing a different look than the strip implies. The
                // creative look is NOT dropped with the style: a preset is a choice made on its own
                // terms, and `selectCandidate` has already put it on the fallback — so the sentence
                // names it on both sides, and the export (`ShootLook.finished`) writes the same.
                let carried = effectiveLook(for: url)?.id
                let shown = models.first.map { ShootLook.choiceLabel(style: $0.label, look: carried) }
                statusMessage = "Ready · the shoot is in \(ShootLook.choiceLabel(style: style.label, look: carried)), "
                    + "but \(style.label) is wrong for this frame — showing \(shown ?? "the best fit") "
                    + "instead\(statusNote)"
            } else if let ruleStyle {
                // D18: a photograph may open off Natural ONLY if the app says on screen that it
                // chose. The panel line under the candidates is the durable half of that sentence;
                // this is the immediate half.
                openedInByRule = ruleStyle.label
                statusMessage = "Ready · opened in \(ruleStyle.label) — Kelvin chose it from this "
                    + "frame's shadow structure\(statusNote)"
            } else {
                statusMessage = "Ready · pick a look, then apply it to the shoot\(statusNote)"
            }
            // Offer to become the default photo app — here, and only here, because this is the first
            // moment the question has a subject. A photograph is on screen with its candidates up, so
            // the user has just seen what a double-click would get them. Asked at launch it would be a
            // modal in front of an empty window. Asks once, ever; see DefaultAppPrompt.
            DefaultAppPrompt.offerIfAppropriate()
            // The automated slider drag, when asked for. Here because it needs what a real drag
            // needs: a photo open and a candidate loaded. See Diagnostics.swift.
            if DemoApply.requested { Task { [weak self] in if let self { await DemoApply.run(self) } } }
            if let steps = StressDrag.steps {
                let baseline = edit.exposureEV
                Task { [weak self] in
                    await StressDrag.run(steps: steps) { [weak self] ev in
                        guard let self else { return }
                        self.edit.exposureEV = baseline + ev
                        self.onEdit()
                    }
                }
            }
        } catch {
            // Only if this load is still THE load. Arrow off an unreadable frame and its decode
            // fails after the next photo's load has begun — without the guard, this error
            // stamped itself over the successor's "Decoding…" and dropped `isProcessing`
            // mid-load, briefly unpausing the read-ahead loop. Every other early-out in this
            // method already guards the same way; the catch was the one that didn't.
            guard imageURL == url else { return }
            statusMessage = "Couldn't read that photo — \(error.localizedDescription)"
            // Said where the photographer is looking, too. The sidebar's "Reading the scene…"
            // spinner waits for candidates, and a photo that never decoded never gets any.
            loadFailure = "Couldn't read this photo. \(error.localizedDescription)"
        }
        guard imageURL == url else { return }
        // Not `false` outright: stepping through the strip during a batch export dropped the flag
        // under the export, and the read-ahead loop stopped yielding to it.
        isProcessing = isExporting
        // The photo is on screen and nobody is waiting: read its neighbors, so the next arrow
        // key meets a frame that is already read. Bounded and re-seeded per move — see
        // `seedNeighborhoodRead`.
        seedNeighborhoodRead()
    }

    func selectCandidate(id: String) {
        guard let candidate = candidates.first(where: { $0.id == id }) else { return }
        selectedCandidateId = id
        showingOriginal = false          // never leave the before/after compare stuck on
        // A pick is the user's, so the rule's disclosure ends here: "Kelvin chose it" must not
        // stand under a candidate the user chose. The open path sets `openedInByRule` AFTER its
        // own `selectCandidate`, so clearing it here cannot erase the disclosure it is about to make.
        openedInByRule = nil
        straighten = 0; hsl = [:]; activeLookId = nil
        // Load the candidate's actual values into the editable set — the user edits from here.
        edit = candidate.baseRecipe.global
        editBaseline = candidate.baseRecipe.global
        baseMasks = candidate.baseRecipe.masks ?? []
        maskEnabled = Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, true) })
        maskStrength = Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, $0.opacity * 100) })
        maskAdjustments = [:]; maskFeather = [:]; maskInvert = [:]
        maskTightness = [:]      // omitted here while `resetMask` cleared it — a slip, not a policy
        // THE SHOOT'S CREATIVE LOOK GOES UP WITH THE CANDIDATE (D29). On a frame the shoot's record
        // claims, "the candidate as the app puts it up" is the candidate plus the carried preset —
        // Soft + Portrait film — and it is the same whichever candidate that is: the curator's
        // fallback when it dropped the shoot's style for this frame, or a tile the photographer
        // clicks to compare. A preset is a creative choice made independently of the style, so a
        // frame that could not be Soft is still in Portrait film. Composed by the same code a click
        // on the look runs, so there is one composition, not a second copy of it.
        if let carried = carriedLook { composeLook(carried.id) }
        updateActiveRecipe()
        resetHistory()          // the chosen candidate is the new base for undo
        // NOTE: selecting/browsing candidates does NOT record a pick — only a deliberate
        // choice (export) does. The pick log has no reader since D18, but a row per click would
        // still make it a record of browsing rather than of choosing.
    }

    /// The work done on one candidate, parked while the photographer looks at another.
    struct CandidateWork {
        var edit: GlobalAdjustments
        var straighten: Double
        var hsl: [String: HSLAdjustment]
        var activeLookId: String?
        var maskEnabled: [String: Bool]
        var maskStrength: [String: Double]
        var maskAdjustments: [String: [String: Double]]
        var maskFeather: [String: Double]
        var maskInvert: [String: Bool]
        var maskTightness: [String: Double]
    }
    /// Per candidate, for the photograph that is open. Cleared with the rest of its state.
    @ObservationIgnored var candidateWork: [String: CandidateWork] = [:]

    /// The photographer choosing a look — a click on a tile, a number key, a pick in compare.
    ///
    /// `selectCandidate` puts a candidate up fresh, which is right when the APP chooses (opening a
    /// photo, applying the shoot's look) and wrong when a person does: every hand edit went with it,
    /// and the undo history was reset in the same call, so a stray "1" during a cull, or a click on
    /// the tile already selected, lost slider work with no way back. Two rules here instead:
    ///
    ///   • The tile you are already on is not a request to start over. Nothing happens.
    ///   • Leaving a candidate parks its work, and coming back to it brings the work back. So
    ///     trying Soft and returning to Natural is a comparison, not a reset.
    func pickCandidate(id: String) {
        guard id != selectedCandidateId, candidates.contains(where: { $0.id == id }) else { return }
        if let current = selectedCandidateId, isCandidateWorkTouched {
            candidateWork[current] = CandidateWork(
                edit: edit, straighten: straighten, hsl: hsl, activeLookId: activeLookId,
                maskEnabled: maskEnabled, maskStrength: maskStrength,
                maskAdjustments: maskAdjustments, maskFeather: maskFeather,
                maskInvert: maskInvert, maskTightness: maskTightness)
        }
        selectCandidate(id: id)
        if let parked = candidateWork.removeValue(forKey: id) {
            edit = parked.edit; straighten = parked.straighten; hsl = parked.hsl
            activeLookId = parked.activeLookId
            maskEnabled = parked.maskEnabled; maskStrength = parked.maskStrength
            maskAdjustments = parked.maskAdjustments; maskFeather = parked.maskFeather
            maskInvert = parked.maskInvert; maskTightness = parked.maskTightness
            updateActiveRecipe()
            resetHistory()
            statusMessage = "Back to your edits on this look"
        }
    }

    /// Whether the candidate on screen carries work beyond what `selectCandidate` would put up.
    /// Narrower than `isTouched`, which also counts hand-drawn masks and heals — those belong to the
    /// photograph and survive a candidate switch, so they are not the candidate's to park.
    private var isCandidateWorkTouched: Bool {
        candidateStateDiffersFromPutUp || straighten != 0
            || !maskAdjustments.isEmpty || !maskFeather.isEmpty
            || !maskInvert.isEmpty || !maskTightness.isEmpty
            || maskEnabled != Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, true) })
            || maskStrength != Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, $0.opacity * 100) })
    }

    /// Revert every manual edit back to the candidate as Kelvin generated it — with the shoot's
    /// creative look still on, where the shoot carries one, because that is how Kelvin put this
    /// frame up. Reset stripping it would leave a frame that differs from the shoot's look, which
    /// `isTouched` would rightly call an edit and save: pressing Reset must not create one.
    func resetToCandidate() {
        edit = editBaseline
        straighten = 0
        hsl = [:]
        activeLookId = nil
        maskEnabled = Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, true) })
        maskStrength = Dictionary(uniqueKeysWithValues: baseMasks.map { ($0.id, $0.opacity * 100) })
        maskAdjustments = [:]; maskFeather = [:]; maskInvert = [:]
        maskTightness = [:]      // omitted here while `resetMask` cleared it — a slip, not a policy
        if let carried = carriedLook { composeLook(carried.id) }
        // A discrete edit: one undo step, and on disk. A bare re-render left the saved edit
        // holding the sliders Reset had just cleared, for batch export and the next launch to find.
        onDiscreteEdit()
    }

    func selectCandidateIndex(_ index: Int) {
        guard index >= 0, index < candidates.count else { return }
        pickCandidate(id: candidates[index].id)
        // Choosing ends the comparison. A number key pressed while comparing is the same decision a
        // click on a tile is, and leaving the grid up afterwards would make the app look like it
        // had not heard.
        comparing = false
    }

    // MARK: Comparing candidates

    /// Whether the compare grid has the canvas.
    var comparing = false
    /// Two at a time or all four. Remembered for the session — someone who wants the survey wants
    /// it on the next frame too — but not persisted, because it is a way of looking rather than a
    /// setting.
    var compareMode: CandidateCompare.Mode = .two
    /// What the chosen candidate is being held against in 2-up. Nil means "the next one".
    var comparePartnerId: String?
    /// Canvas-resolution renders, keyed by candidate id.
    ///
    /// The picker's own thumbnails are 768 px because at 62 points that is ample; shown a foot wide
    /// they are not, and the whole point of this view is that the difference should be visible. So
    /// the candidates are re-rendered once, on the proxy the canvas itself draws, through the same
    /// `Renderer` call — a comparison of anything other than what you would actually get is worse
    /// than no comparison.
    private(set) var compareRenders: [String: NSImage] = [:]
    /// Guards a render batch against the photograph moving on under it, exactly like the candidate
    /// build it mirrors.
    @ObservationIgnored private var compareRenderToken = 0

    /// Comparing needs two things to compare and a proxy to draw them from.
    var canCompare: Bool { candidates.count >= 2 && proxyCI != nil }

    func toggleCompare() {
        if comparing { comparing = false; return }
        guard canCompare else { return }
        if selectedCandidateId == nil { selectedCandidateId = candidates.first?.id }
        comparing = true
        buildCompareRenders()
    }

    func closeCompare() { comparing = false }

    /// The pick, made from the compare view — which is the reason the view exists.
    func pickFromCompare(id: String) {
        pickCandidate(id: id)
        comparing = false
    }

    /// Render every curated candidate at proxy resolution, off the main actor.
    ///
    /// Four renders of a 1200 px proxy, measured at roughly 20 ms each on this machine, so the grid
    /// is soft for about a tenth of a second and then sharp. Deliberately NOT done when the
    /// candidates are built: most photographs are never compared, and paying for four extra renders
    /// on every frame of a 400-frame shoot to serve the ones that are is the wrong trade.
    private func buildCompareRenders() {
        guard let proxy = proxyCI else { return }
        let items = candidates.map { (id: $0.id, recipe: $0.baseRecipe) }
        let masks = proxyMaskBitmaps
        let url = imageURL
        compareRenderToken += 1
        let token = compareRenderToken
        Task { [weak self] in
            let rendered = await Offload.run(.render) { () -> CompareRenders in
                var out: [String: NSImage] = [:]
                for item in items {
                    let ci = Renderer.render(proxy, with: item.recipe, maskBitmaps: masks)
                    if let cg = AppState.sharedContext.createCGImage(ci, from: ci.extent) {
                        out[item.id] = NSImage(cgImage: cg, size: .zero)
                    }
                }
                return CompareRenders(images: out)
            }
            guard let self, self.compareRenderToken == token, self.imageURL == url else { return }
            self.compareRenders = rendered.images
        }
    }

    /// Boxed for the same reason `CandidateBatch` is: `NSImage` crosses the actor boundary here and
    /// the box is where that is said out loud.
    private struct CompareRenders: @unchecked Sendable {
        let images: [String: NSImage]
    }

    func onEdit() {
        MainWork.time("updateActiveRecipe") { updateActiveRecipe() }
        MainWork.time("scheduleCommit") { scheduleCommit() }
    }

    /// True while a Fix click is still working, so a second click can't start a parallel loop.
    private(set) var fixInProgress = false

    /// Apply a targeted correction for a flagged craft issue — the "Fix" the warning offers.
    ///
    /// One nudge often isn't enough — a badly over-saturated frame needs more than −16 saturation —
    /// so a click nudges more than once. But the nudges are RELATIVE, and an earlier version simply
    /// repeated them while the flag was up, which compounds: on a cat beside a pale pink toy, one
    /// click drove `highlights` to −100 and turned the toy vividly orange. The convergence rules —
    /// an excursion budget, evidence that the nudge is working, and a refusal to clip colour on
    /// the way — live in `CraftFix` in Core, where they are tested against the real renderer.
    ///
    /// The loop runs off the main thread: it renders and measures the proxy once per pass, and
    /// only the settled result comes back. It used to be driven from `scheduleCommit`, which fires
    /// after *any* edit — so a slider the user dragged afterwards could trigger another nudge.
    func applyFix(_ issue: AestheticEvaluator.Issue) {
        // Subject problems are fixed ON THE SUBJECT, not globally — the frame as a whole is not the
        // problem, the person in it is.
        if CraftFix.subjectStep(for: issue) != nil { applySubjectFix(issue); return }

        guard !fixInProgress, let proxy = proxyCI, let recipe = activeRecipe else { return }
        // BLOWN HIGHLIGHTS IN THE SKY ARE FIXED IN THE SKY. A global pull takes the lift back off
        // the foreground too — the people go dark again to save the clouds — when what a
        // photographer does is hold the sky down with a graduated filter and keep the rest. So the
        // sky goes first, through its own mask (`SkyGuard`, the same closed loop the engine now
        // runs at compose); only clipping it does not account for falls through to the global loop.
        if issue == .blownHighlights, proxyMaskBitmaps["sky"] != nil, !skyFixTried {
            applySkyFix(proxy: proxy, recipe: recipe)
            return
        }
        skyFixTried = false
        fixInProgress = true
        let start = edit
        // WHICH PHOTOGRAPH THIS RUN IS ABOUT, captured before the work starts.
        //
        // `CraftFix.converge` renders and measures the proxy once per pass, so it runs for seconds.
        // Every landing site in this file that assigns edit state has to say which photo it was
        // measuring — `loadPhoto` guards three times, renders carry a `renderedURL` — and these fix
        // paths were the ones that did not. Click Fix, arrow to the next frame, and photo A's
        // converged exposure and contrast were written onto photo B and then persisted by
        // `scheduleCommit`. Silent, plausible, and wrong: exactly the bug the sessions cache was
        // built to stop.
        let photo = imageURL
        let input = RenderInput(
            recipe: recipe, proxy: proxy,
            bitmaps: canvasMaskBitmaps
                .merging(brushBitmaps(extent: proxy.extent)) { _, baked in baked }
                .merging(wandBitmaps(extent: proxy.extent, source: proxy)) { _, grown in grown })
        Task.detached(priority: .userInitiated) {
            // On the vision lane: every probe renders and reads Vision. See `Offload`.
            let settled = await Offload.run(.vision) {
                // Vision's face-rectangle detector fires on animals — it reports a face on a cat —
                // so every skin rule would otherwise be applied to fur. The semantic person
                // segmentation answers honestly, and its cost is one click's worth, not one
                // render's.
                let isPerson = SubjectMask.person(in: input.proxy) != nil
                return try? CraftFix.converge(issue: issue, from: start,
                                              subjectIsPerson: isPerson) { g in
                    var recipe = input.recipe
                    recipe.global = g
                    let rendered = Renderer.render(input.proxy, with: recipe, maskBitmaps: input.bitmaps)
                    return CraftFix.Reading(stats: try ImageStatistics.compute(rendered),
                                            face: FaceSkin.read(in: rendered))
                }
            }
            await MainActor.run {
                // Cleared even when the result is discarded, or the Fix buttons stay wedged on the
                // photograph you moved to.
                self.fixInProgress = false
                guard self.imageURL == photo else { return }
                // ALWAYS SAY WHAT HAPPENED. The loop returns why it stopped, and this used to throw
                // that away and return quietly whenever nothing moved — so a Fix that was refused
                // looked exactly like a Fix button that was broken. Reported that way.
                self.statusMessage = Self.fixStatus(issue, settled)
                guard let settled, settled.global != self.edit else { return }
                self.edit = settled.global
                self.onEdit()
            }
        }
    }

    /// Set while a sky fix hands over to the global loop, so the second call skips the sky.
    @ObservationIgnored private var skyFixTried = false

    /// Hold the sky down through its mask until the clipping the edit added there is gone. Falls
    /// through to the global loop when the sky is not where the clipping is.
    private func applySkyFix(proxy: CIImage, recipe: Recipe) {
        fixInProgress = true
        let photo = imageURL
        let job = SkyFixJob(proxy: proxy, recipe: recipe, bitmaps: canvasMaskBitmaps)
        Task { [weak self] in
            let protected = await Offload.run(.render, qos: .userInitiated) { () -> SkyFixResult in
                guard let frame = SkyGuard.frame(proxy: job.proxy, bitmaps: job.bitmaps, force: true)
                else { return SkyFixResult(mask: nil) }
                let out = SkyGuard.protect(job.recipe, on: frame)
                return SkyFixResult(mask: out == job.recipe ? nil : out.masks?.first { $0.type == "sky" })
            }
            guard let self else { return }
            self.fixInProgress = false
            guard self.imageURL == photo else { return }
            guard let sky = protected.mask else {
                // Not the sky's clipping: the global loop gets its turn, and says what it did.
                self.skyFixTried = true
                self.applyFix(.blownHighlights)
                return
            }
            if !self.baseMasks.contains(where: { $0.id == sky.id }) {
                self.baseMasks.append(sky)
                self.maskEnabled[sky.id] = true
            }
            self.maskAdjustments[sky.id] = sky.adjustments
            self.onEdit()
            self.statusMessage = "Held the sky down to bring its highlights back — the rest of the "
                + "photo is unchanged"
        }
    }
    private struct SkyFixJob: @unchecked Sendable {
        let proxy: CIImage
        let recipe: Recipe
        let bitmaps: [String: CIImage]
    }
    private struct SkyFixResult: @unchecked Sendable { let mask: Mask? }

    /// The sentence a single Fix leaves on the status line — one for every way the loop can stop.
    static func fixStatus(_ issue: AestheticEvaluator.Issue, _ result: CraftFix.Result?) -> String {
        guard let result else { return "Couldn't measure this photo — nothing changed" }
        let what: String
        switch issue {
        case .blownHighlights:   what = "the blown highlights"
        case .crushedShadows:    what = "the crushed shadows"
        case .flat:              what = "the flatness"
        case .colorCast:         what = "the colour cast"
        case .shadowDetailLost:  what = "the lost shadow detail"
        case .skinOverSaturated: what = "the skin's saturation"
        case .skinAshy:          what = "the ashy skin"
        case .skinHue:           what = "the skin's hue"
        case .subjectFlat:       what = "the flat subject"
        case .subjectTooDark:    what = "the dark subject"
        case .subjectBlown:      what = "the subject's highlights"
        }
        switch result.outcome {
        case .resolved:
            return "Fixed \(what)"
        case .notFlagged:
            return "Nothing to fix — \(what) had already cleared"
        case .notApplicable:
            return "No automatic fix for \(what) on this photo — the sliders can still reach it"
        case .noProgress where result.passes == 0:
            return "Fix couldn't improve \(what) here — that detail isn't in the file to recover"
        case .wouldHarm where result.passes == 0:
            return "Didn't fix \(what) — going further would damage the rest of the photo"
        case .budgetSpent where result.passes == 0:
            return "Already corrected as far as an automatic fix goes — use the sliders to go further"
        case .noProgress, .wouldHarm, .budgetSpent:
            return "Improved \(what), but not all the way — click Fix again, or use the sliders"
        }
    }

    /// Resolve every flagged craft issue in one click.
    ///
    /// Not a loop over `applyFix`. The corrections pull against each other — `.flat` adds contrast
    /// while `.crushedShadows` takes it out, `.blownHighlights` narrows the range that `.flat`
    /// complains about — so run in sequence they trade the photograph back and forth, each one
    /// reading as a success on its own metric while it undoes the last. The order, the rule for
    /// which of a contradictory pair wins, and the end-to-end check that throws the whole excursion
    /// away if the frame did not actually improve all live in `CraftFix.fixAll`, in Core, where they
    /// are measured against the real renderer.
    ///
    /// ONE undo step: the settled state is assigned once, so the coalescing commit records a single
    /// entry however many corrections the run applied.
    func applyFixAll() {
        guard !fixInProgress, let proxy = proxyCI, let recipe = activeRecipe else { return }
        fixInProgress = true
        statusMessage = "Working through the craft flags…"
        let start = edit
        let photo = imageURL            // see `applyFix`: this run belongs to one photograph
        let input = RenderInput(
            recipe: recipe, proxy: proxy,
            bitmaps: canvasMaskBitmaps
                .merging(brushBitmaps(extent: proxy.extent)) { _, baked in baked }
                .merging(wandBitmaps(extent: proxy.extent, source: proxy)) { _, grown in grown })
        Task.detached(priority: .userInitiated) {
            let run = await Offload.run(.vision) {
                let isPerson = SubjectMask.person(in: input.proxy) != nil
                return try? CraftFix.fixAll(from: start, subjectIsPerson: isPerson) { g in
                    var recipe = input.recipe
                    recipe.global = g
                    let rendered = Renderer.render(input.proxy, with: recipe, maskBitmaps: input.bitmaps)
                    return CraftFix.Reading(stats: try ImageStatistics.compute(rendered),
                                            face: FaceSkin.read(in: rendered))
                }
            }
            await MainActor.run {
                self.fixInProgress = false
                guard self.imageURL == photo else { return }
                guard let run else {
                    self.statusMessage = "Couldn't measure this photo — nothing changed"
                    return
                }
                if run.global != self.edit {
                    self.edit = run.global
                    self.onEdit()
                }
                self.statusMessage = Self.fixAllStatus(run)
            }
        }
    }

    /// What the run actually achieved, in the status line. It must never claim more than it did:
    /// the flags it could not clear are still on screen with their own Fix buttons, and a run that
    /// handed the photo back untouched says so rather than going quiet and looking successful.
    private static func fixAllStatus(_ run: CraftFix.RunResult) -> String {
        let total = run.resolved.count + run.remaining.count
        switch run.outcome {
        case .nothingToDo:
            return "Nothing flagged — this frame is already clean"
        case .allResolved:
            return "Fixed all \(total) craft flag\(total == 1 ? "" : "s")"
        case .partlyResolved where run.resolved.isEmpty:
            return "Eased what it could · \(run.remaining.count) still flagged"
        case .partlyResolved where run.deferred.count == run.remaining.count:
            // Subject flags are deferred BEFORE any work starts (`deferredForSubject` is intersected
            // with the starting issues), so "they pull against what was fixed" stated a reason the
            // code knows to be false — nothing was tried against them at all.
            return "Fixed \(run.resolved.count) of \(total) · "
                + "\(run.remaining.count) need their own Fix"
        case .partlyResolved:
            return "Fixed \(run.resolved.count) of \(total) · \(run.remaining.count) still flagged"
        case .nothingSafeToDo:
            return "Left as it was — no automatic fix here without breaking something else"
        case .reverted:
            return "Left as it was — every fix cost the photo more than it bought"
        }
    }

    /// One click of a subject fix — `.subjectTooDark`, `.subjectBlown`, `.subjectFlat` — pressed to
    /// the fixed point of the control that corrects it.
    ///
    /// THE BUG THIS EXISTS FOR. This used to apply one fixed nudge per click with nothing measuring
    /// the result: +0.35 EV on the subject mask for `.subjectTooDark`, whatever the photo. On a
    /// backlit portrait that is a sixth of the correction, so the reported behaviour followed
    /// exactly — click, the picture changes, the warning stays; click, it changes again, the
    /// warning stays; and from the seventh click the mask was pinned at its ±2 EV ceiling and the
    /// button did nothing at all while still being offered. The mask itself was working perfectly:
    /// measured, face luma went 0.217 → 0.409 over those six clicks. The nudge was simply the wrong
    /// size and nobody was checking.
    ///
    /// Now the step is SIZED from what is measured (see `CraftFix.subjectStep`) and pressed by
    /// `CraftFix.convergeSubject`, which re-renders and re-measures between passes and stops the
    /// moment the flag clears, the control runs out, or a pass fails to earn its place. One click,
    /// one answer. And when the answer is "this cannot be finished", `canFix` stops offering the
    /// button rather than leaving the user to discover it by clicking.
    ///
    /// Off the main thread, like the global fix: it renders and measures the proxy once per pass.
    private func applySubjectFix(_ issue: AestheticEvaluator.Issue) {
        guard !fixInProgress, let proxy = proxyCI, let recipe = activeRecipe else { return }
        guard hasPerson else {
            // No segmentation, no mask, no control. `adjustSubjectMask` used to return silently
            // here, which is a button that does nothing and does not say why.
            exhaustedFixes.insert(issue)
            statusMessage = "No subject \(Branding.displayName) can isolate in this frame — that one needs a mask you draw"
            return
        }
        // The subject mask the fixes accumulate on. Found (not created) up front, so the loop can
        // measure trial values without mutating anything the user would see.
        let existing = userMasks.first { $0.kind == .subject }
        let maskId = existing?.id ?? UUID()
        let saturation = existing?.saturation ?? 0
        let start = CraftFix.SubjectState(exposureEV: existing?.exposure ?? 0,
                                          contrast: existing?.contrast ?? 0)
        let others = (recipe.masks ?? []).filter { $0.id != maskId.uuidString }
        fixInProgress = true
        // See `applyFix`. This one lands via `adjustSubjectMask`, so without the guard it writes a
        // converged subject exposure into whichever photograph's mask stack happens to be open.
        let photo = imageURL
        let input = RenderInput(
            recipe: recipe, proxy: proxy,
            bitmaps: canvasMaskBitmaps
                .merging(brushBitmaps(extent: proxy.extent)) { _, baked in baked }
                .merging(wandBitmaps(extent: proxy.extent, source: proxy)) { _, grown in grown })
        Task.detached(priority: .userInitiated) {
            let settled = await Offload.run(.vision) {
                try? CraftFix.convergeSubject(issue: issue, from: start) { state in
                    var trial = input.recipe
                    var vm = UserMaskVM(kind: .subject)
                    vm.id = maskId
                    vm.exposure = state.exposureEV
                    vm.contrast = state.contrast
                    vm.saturation = saturation
                    trial.masks = others + [vm.toMask()]
                    let rendered = Renderer.render(input.proxy, with: trial, maskBitmaps: input.bitmaps)
                    return CraftFix.Reading(stats: try ImageStatistics.compute(rendered),
                                            face: FaceSkin.read(in: rendered))
                }
            }
            await MainActor.run {
                self.fixInProgress = false
                guard self.imageURL == photo else { return }
                guard let settled else {
                    self.statusMessage = "Couldn't measure this photo — nothing changed"
                    return
                }
                if settled.passes > 0 {
                    self.adjustSubjectMask { mask in
                        mask.exposure = settled.state.exposureEV
                        mask.contrast = settled.state.contrast
                    }
                    self.onEdit()
                }
                switch settled.outcome {
                case .resolved:
                    self.statusMessage = "Fixed · \(issue.message)"
                case .notFlagged:
                    // Said, not skipped: a click that changes nothing and says nothing reads as a
                    // broken button (reported on the global Fix, which had the same silence).
                    self.statusMessage = "Nothing to fix — \(issue.message) had already cleared"
                default:
                    // The control has gone as far as it goes. Record it so the button stops being
                    // offered: a fix that provably cannot finish must say so, not invite a
                    // seventh click.
                    self.exhaustedFixes.insert(issue)
                    self.statusMessage = Self.subjectFixStatus(issue, settled)
                }
            }
        }
    }

    /// What a subject click actually achieved, in the status line — never claiming more than it did.
    private static func subjectFixStatus(_ issue: AestheticEvaluator.Issue,
                                         _ result: CraftFix.SubjectResult) -> String {
        switch result.outcome {
        case .noProgress, .notApplicable:
            return "No automatic fix for \(issue.message) on this frame — the subject controls "
                + "can't move it"
        case .wouldHarm:
            return "Went as far as it could · any further and the subject starts losing detail"
        default:
            return result.passes > 0
                ? "Eased \(issue.message) as far as the subject control goes — still flagged"
                : "The subject control is already at its limit here"
        }
    }

    /// Whether the Fix button should be offered for `issue` at all.
    ///
    /// Global fixes are always offerable — `CraftFix.converge` decides for itself whether a step is
    /// worth taking and hands the photo back untouched if not. The subject family is different: its
    /// controls have hard ceilings (±2 EV, ±30 contrast), and a mask already sitting on one has
    /// nothing left to give however many times the button is pressed. Asked of the CURRENT
    /// measurement rather than cached, so a user who pulls the subject exposure back down gets the
    /// button back.
    func canFix(_ issue: AestheticEvaluator.Issue) -> Bool {
        guard CraftFix.subjectStep(for: issue) != nil else { return true }
        guard hasPerson, !exhaustedFixes.contains(issue), let reading = lastCraftReading else {
            return false
        }
        let mask = userMasks.first { $0.kind == .subject }
        return CraftFix.subjectStep(for: issue, reading: reading,
                                    exposureEV: mask?.exposure ?? 0,
                                    contrast: mask?.contrast ?? 0) != nil
    }

    /// Find the subject mask, creating one if this is the first subject fix, and adjust it.
    /// Repeated fixes accumulate on the same mask rather than stacking up duplicates.
    private func adjustSubjectMask(_ change: (inout UserMaskVM) -> Void) {
        guard hasPerson else { return }     // nothing to act on; the flag will simply persist
        if let i = userMasks.firstIndex(where: { $0.kind == .subject }) {
            change(&userMasks[i])
        } else {
            var m = UserMaskVM(kind: .subject)
            m.exposure = 0                  // start neutral; the change below supplies the amount
            change(&m)
            userMasks.append(m)
        }
    }

    /// Apply a creative look on top of the current candidate — or clear it with nil. Looks are
    /// deltas on the candidate's baseline, so switching between them never compounds: each one is
    /// applied to the untouched baseline rather than to whatever the last look left behind.
    func applyLook(_ id: String?) {
        composeLook(id)
        onEdit()
    }

    /// The state change a look makes, without the commit: `applyLook` is a person's click and
    /// records an undo step; the app putting a shoot's carried look up (`selectCandidate`) is part
    /// of putting the frame up, and must not leave a step that undoes the frame into a look nobody
    /// chose. One body, so the carried look lands exactly as a click on it would.
    private func composeLook(_ id: String?) {
        activeLookId = id
        var g = editBaseline
        if let id, let look = LookPreset.named(id) {
            look.apply(to: &g)
            // ONLY when the look actually carries one. `hsl = look.hsl ?? [:]` wiped hand-tuned
            // per-band colour on every look tap — and most looks carry no `hsl` at all, so
            // choosing any of them silently discarded work in a panel the user was not looking at.
            // Clearing the look does the same. Undoable, but nothing said it had happened.
            if let lookHSL = look.hsl { hsl = lookHSL }
        }
        edit = g
    }

    /// The active look, resolved from the library. Its structured limbs (mono, curve) are
    /// folded into the rendered recipe by `updateActiveRecipe`.
    private var activeLook: LookPreset? {
        activeLookId.flatMap { LookPreset.named($0) }
    }

    /// Level the horizon automatically (Vision). No-op if no clear horizon is found.
    func autoStraighten() {
        // Vision, off the actor. `HorizonDetector` performs a `VNDetectHorizonRequest`, and this
        // ran it synchronously on `@MainActor` — the same class of freeze as export and batch, just
        // shorter, so it read as the button being slow rather than as the window being blocked.
        guard let proxy = proxyCI else { return }
        let input = ImageBox(image: proxy)
        let photo = imageURL            // see `applyFix`: a horizon belongs to one photograph
        Task { [weak self] in
            let deg = await Offload.run(.vision) {
                HorizonDetector.levelingAngle(in: input.image)
            }
            guard let self, self.imageURL == photo else { return }
            // EVERY outcome says something. This returned silently when no horizon was found and
            // rotated by ~0° when the frame was already level — two different kinds of nothing,
            // both indistinguishable from a broken button. Reported as exactly that.
            guard let deg else {
                self.statusMessage = "No clear horizon on this frame — drag Straighten by eye instead"
                return
            }
            let target = min(15, max(-15, deg))
            if abs(target - self.straighten) < 0.05 {
                self.statusMessage = abs(target) < 0.05
                    ? "Already level — no rotation needed"
                    : String(format: "Already levelled at %+.1f° — nothing to change", target)
                return
            }
            self.straighten = target
            self.onEdit()
            self.statusMessage = String(format: "Levelled — rotated %+.1f°", target)
        }
    }

    /// A `CIImage` on its way to a detached task. Boxed to say the crossing is deliberate.
    private struct ImageBox: @unchecked Sendable { let image: CIImage }

    // MARK: Undo / redo (coalesced edit history)

    var canUndo = false
    var canRedo = false
    @ObservationIgnored private var undoStack: [EditSnapshot] = []
    @ObservationIgnored private var redoStack: [EditSnapshot] = []
    @ObservationIgnored private var committed: EditSnapshot?
    @ObservationIgnored private var commitToken = 0

    private func snapshot() -> EditSnapshot {
        EditSnapshot(edit: edit, userMasks: userMasks, maskEnabled: maskEnabled,
                     maskStrength: maskStrength, straighten: straighten, hsl: hsl,
                     healSpots: healSpots, activeLookId: activeLookId, baseMasks: baseMasks,
                     maskAdjustments: maskAdjustments, maskFeather: maskFeather,
                     maskTightness: maskTightness, maskInvert: maskInvert)
    }
    private func applySnapshot(_ s: EditSnapshot) {
        edit = s.edit; userMasks = s.userMasks; maskEnabled = s.maskEnabled
        maskStrength = s.maskStrength; straighten = s.straighten; hsl = s.hsl
        healSpots = s.healSpots
        activeLookId = s.activeLookId; baseMasks = s.baseMasks
        maskAdjustments = s.maskAdjustments; maskFeather = s.maskFeather
        maskTightness = s.maskTightness; maskInvert = s.maskInvert
        updateActiveRecipe()
    }
    /// Put the state an undo or redo just restored on disk, and keep the filmstrip's dot honest.
    ///
    /// Undo used to change only what was on screen. The saved edit still held the step the
    /// photographer had taken back, and batch export and the next launch both read the saved
    /// edit — so the canvas showed one photograph and "Export edited" wrote another.
    private func persistRestoredState() {
        guard !perPhotoStateIsCleared, let url = loadedURL else { return }
        if isTouched { editedURLs.insert(url) } else { editedURLs.remove(url) }
        persistEdit(for: url)
    }
    /// Reset the history to the current state — call when a fresh candidate/photo becomes the base.
    /// A new base also re-opens the question of which fixes are reachable, so anything a subject
    /// fix gave up on is forgotten here rather than following the user to the next photograph.
    func resetHistory() {
        undoStack = []; redoStack = []; committed = snapshot(); exhaustedFixes = []
        refreshUndoState()
    }

    /// After an edit burst settles (~0.45 s of no further edits), record the prior stable state as
    /// one undo step — so dragging a slider is a single undo, not hundreds.
    private func scheduleCommit() {
        commitToken += 1
        let t = commitToken
        // WHOSE edit this is, decided now rather than in 0.45 s. Keyed on `imageURL`, a commit
        // scheduled for one photograph and landing after a switch wrote that photograph's numbers
        // under the next one's name — or, if the state had been cleared in between, read as
        // untouched and deleted the next one's saved edit. `loadedURL` is the ownership boundary
        // (see its doc); it moves only when a decode lands or a cached session is restored.
        let owner = loadedURL
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.landCommit(token: t, owner: owner)
        }
    }

    /// The coalesced commit, landing. Split from `scheduleCommit` so a test can land one directly
    /// instead of spinning the run loop for the coalescing delay — which ran whatever earlier tests
    /// had left queued on the main queue, and made the cleared-window test the one that paid for it.
    func landCommit(token t: Int, owner: URL?) {
        // AND NOT WHILE THE PANEL BELONGS TO NOBODY. `clearPerPhotoState` bumps the token, which
        // cancels a commit already pending — but a slider nudged AFTER the clear, while the next
        // decode runs (or after it failed), scheduled a fresh one with `loadedURL` still naming
        // the photograph just left. It then filed the empty panel under that photograph and
        // `persistEdit` read "untouched" as "delete the saved edit".
        guard commitToken == t, loadedURL == owner, !perPhotoStateIsCleared else { return }
        if let prev = committed, prev != snapshot() {
            undoStack.append(prev)
            if undoStack.count > 60 { undoStack.removeFirst() }
            redoStack.removeAll()
        }
        committed = snapshot()
        refreshUndoState()
        // Keep the filmstrip's "edited" dot honest as you work, not just on switch, and put
        // the edit on disk so quitting the app doesn't throw the work away.
        if let url = owner {
            if isTouched { editedURLs.insert(url) } else { editedURLs.remove(url) }
            persistEdit(for: url)
        }
    }
    /// The token the next `scheduleCommit` will land with — for the test that lands one by hand.
    var pendingCommitToken: Int { commitToken }
    private func refreshUndoState() { canUndo = !undoStack.isEmpty; canRedo = !redoStack.isEmpty }

    /// Commit the current state as an undo step *now*, instead of when the edit burst settles.
    ///
    /// The 0.45 s coalescing exists so dragging a slider is one undo rather than hundreds. A
    /// discrete click is the opposite case: two heals a quarter-second apart are two decisions, and
    /// merging them means one ⌘Z removes a spot the user did not ask it to. Bumping `commitToken`
    /// cancels whatever coalesced commit was already pending.
    private func commitNow() {
        commitToken += 1
        if let prev = committed, prev != snapshot() {
            undoStack.append(prev)
            if undoStack.count > 60 { undoStack.removeFirst() }
            redoStack.removeAll()
        }
        committed = snapshot()
        refreshUndoState()
        // `loadedURL`, not `imageURL`, and never while the panel is cleared — the same ownership
        // rule as `scheduleCommit`. `imageURL` moves the instant a switch starts, so a discrete
        // click landing mid-switch filed the outgoing photograph's panel under the incoming one.
        if !perPhotoStateIsCleared, let url = loadedURL {
            if isTouched { editedURLs.insert(url) } else { editedURLs.remove(url) }
            persistEdit(for: url)
        }
    }

    /// Re-render and record one undo step, for edits that arrive as discrete clicks rather than
    /// as a drag. See `commitNow`.
    func onDiscreteEdit() {
        updateActiveRecipe()
        commitNow()
    }

    func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(snapshot()); committed = prev
        applySnapshot(prev); refreshUndoState(); persistRestoredState()
    }
    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(snapshot()); committed = next
        applySnapshot(next); refreshUndoState(); persistRestoredState()
    }

    /// Which brush mask is currently being painted (drag on the preview paints into it), and the
    /// brush size (fraction of the smaller edge).
    var paintingMaskId: UUID?
    var brushRadius = 0.09
    /// The user mask being edited ON THE CANVAS (drag its handles to move/size it).
    /// WHICH MASK IS BEING WORKED ON — auto (subject/sky) or hand-drawn, one selection covering
    /// both. It used to be `selectedUserMaskId: UUID?`, which could only ever name a hand-drawn
    /// mask, and that single gap produced the reported bug: the sky came up covered in red that
    /// you could not edit or dismiss.
    ///
    /// What actually happened is that with nothing selected, the overlay fell back to "the first
    /// enabled auto mask" and drew it. So the red was not the sky mask being ON, it was the
    /// overlay GUESSING — and since an auto mask could not be selected, there was no way to edit
    /// the thing you were looking at, and no way to deselect it to make the red go away. An
    /// overlay that shows something the selection model cannot name is an overlay with no off
    /// switch.
    enum MaskRef: Equatable {
        case auto(String)       // "subject", "sky" — the engine's own masks
        case user(UUID)         // anything hand-drawn or picked from the subject list
    }
    var selectedMask: MaskRef?

    /// The hand-drawn selection, for the call sites that only make sense for one (canvas handles,
    /// brush painting). Setting it selects; reading it yields nil when an auto mask is selected.
    var selectedUserMaskId: UUID? {
        get { if case .user(let id) = selectedMask { return id } else { return nil } }
        set { selectedMask = newValue.map { .user($0) } }
    }

    /// Show me this mask — or, if it is already the one being shown, put the selection down.
    ///
    /// The other half of the same reported bug. Selecting a hand-drawn mask assigned
    /// unconditionally, so a selection could be moved to another mask but never cleared, and
    /// everything the canvas draws for the selected mask (a subject's outline, a gradient's
    /// handles) stayed until the mask was DELETED. Reaching for the trash to dismiss an annotation
    /// is how a photographer loses the adjustments they just made.
    ///
    /// Auto masks have toggled since the day they became selectable, for this exact reason. This is
    /// the same rule for the other half of the panel.
    func toggleMaskSelection(_ id: UUID) {
        if selectedUserMaskId == id {
            selectedMask = nil
            // With nothing selected the overlay draws nothing, so a still-armed brush would be
            // painting strokes the canvas has stopped showing. Putting the mask down puts the
            // brush down.
            if paintingMaskId == id { paintingMaskId = nil }
            if tappingMaskId == id { tappingMaskId = nil }     // and the object taps, same reason
        } else {
            selectedUserMaskId = id
        }
        // Rebuilds the render, which is what chooses the overlay bitmap. Without it the red stays
        // on the mask that is no longer selected.
        onEdit()
    }

    // MARK: Canvas coordinate mapping (view ⇄ normalised image space)

    /// The geometry currently applied to the preview (nil when the photo isn't straightened).
    var activeGeometry: Geometry? {
        straighten != 0 ? Geometry(rotateDeg: straighten, crop: nil, lensCorrection: false) : nil
    }

    /// The extent of the image AS DISPLAYED — after straighten/crop. The preview shows the framed
    /// result, so the letterbox must use its aspect, not the uncropped source's.
    private var framedExtent: CGRect {
        guard let proxy = proxyCI else { return .zero }
        guard straighten != 0 else { return proxy.extent }
        return Renderer.largestInscribedRect(proxy.extent, angleDeg: straighten)
    }

    /// The rectangle the image actually occupies inside the padded preview area, accounting for
    /// the current zoom + pan — so on-canvas masks and brush strokes stay aligned when zoomed.
    func imageRect(in container: CGSize, pad: CGFloat = 24) -> CGRect {
        let availW = container.width - 2 * pad, availH = container.height - 2 * pad
        let framed = framedExtent
        guard framed.width > 0, framed.height > 0, availW > 0, availH > 0 else { return .zero }
        let aspect = framed.width / framed.height
        var w = availW, h = availH
        if aspect > availW / availH { h = availW / aspect } else { w = availH * aspect }
        w *= zoom; h *= zoom
        let cx = container.width / 2 + pan.width
        let cy = container.height / 2 + pan.height
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    func resetZoom() { zoom = 1; pan = .zero }

    /// Space: back and forth between fitted and the last magnification used, which is how every
    /// other editor's spacebar behaves. Remembering the ratio matters — a zoom toggle that always
    /// returned to 2× would lose the 6× someone was inspecting focus at.
    private(set) var lastZoomRatio: Double = 2
    func toggleZoomRatio() {
        if zoom > 1.01 { lastZoomRatio = zoom; setZoom(1) } else { setZoom(lastZoomRatio) }
    }

    /// `U`: clear whatever decision this frame carries. `FlagStore.toggle` clears by re-applying the
    /// same flag, so the honest way to unflag is to ask what it has and repeat it.
    func clearFlagOnCurrent() {
        guard let url = imageURL, let current = flags[url] else { return }
        setFlag(current, for: url)
    }

    /// `/`: fold the strip away, or bring it back. Written through `FilmstripFold` so that using the
    /// key counts as a decision exactly as clicking the control does — otherwise the next photo
    /// opened would quietly overrule it.
    func toggleFilmstrip() {
        let now = UserDefaults.standard.bool(forKey: FilmstripFold.expandedKey)
        FilmstripFold.recordUserChoice(expanded: !now)
    }

    /// `⌘I`: invert whichever mask is selected, auto or hand-drawn.
    func invertSelectedMask() {
        switch selectedMask {
        case .auto(let id):
            maskInvert[id] = !(maskInvert[id] ?? false)
        case .user(let id):
            guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
            userMasks[i].invert.toggle()
        case nil:
            return
        }
        onEdit()
    }

    /// `⇧]` / `⇧[`: soften or harden the selected mask's edge.
    func adjustSelectedFeather(by delta: Double) {
        func clamp(_ v: Double) -> Double { min(100, max(0, v)) }
        switch selectedMask {
        case .auto(let id):
            let current = maskFeather[id] ?? baseMasks.first { $0.id == id }?.feather ?? 0
            maskFeather[id] = clamp(current + delta)
        case .user(let id):
            guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
            userMasks[i].feather = clamp(userMasks[i].feather + delta)
        case nil:
            return
        }
        onEdit()
    }
    func setZoom(_ z: Double) { zoom = min(8, max(1, z)); if zoom == 1 { pan = .zero } }
    /// Mask coordinates are stored in SOURCE space (masks are applied before geometry), while the
    /// preview shows the FRAMED image — so both directions route through the renderer's geometry
    /// transform. Without this a mask placed on a straightened photo lands offset.
    func normToView(_ nx: Double, _ ny: Double, in rect: CGRect) -> CGPoint {
        let f = Renderer.framedNormalized(fromSource: CGPoint(x: nx, y: ny),
                                          geometry: activeGeometry,
                                          sourceExtent: proxyCI?.extent ?? .zero)
        return CGPoint(x: rect.minX + f.x * rect.width, y: rect.minY + f.y * rect.height)
    }
    func viewToNorm(_ p: CGPoint, in rect: CGRect) -> (Double, Double) {
        guard rect.width > 0, rect.height > 0 else { return (0.5, 0.5) }
        let framed = CGPoint(x: (p.x - rect.minX) / rect.width, y: (p.y - rect.minY) / rect.height)
        let s = Renderer.sourceNormalized(fromFramed: framed, geometry: activeGeometry,
                                          sourceExtent: proxyCI?.extent ?? .zero)
        return (Double(s.x), Double(s.y))
    }

    private func withMask(_ id: UUID, _ body: (inout UserMaskVM) -> Void) {
        guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
        body(&userMasks[i]); onEdit()
    }
    func moveMask(_ id: UUID, to nx: Double, _ ny: Double) {
        withMask(id) { $0.cx = min(1, max(0, nx)); $0.cy = min(1, max(0, ny)) }
    }
    /// Resize a radial mask so its edge passes through the dragged point.
    func resizeRadial(_ id: UUID, edgeAt p: CGPoint, in rect: CGRect) {
        guard let m = userMasks.first(where: { $0.id == id }) else { return }
        let c = normToView(m.cx, m.cy, in: rect)
        let distPx = ((p.x - c.x) * (p.x - c.x) + (p.y - c.y) * (p.y - c.y)).squareRoot()
        // The drag is measured against the FRAMED image on screen, but `radius` is a fraction of
        // the SOURCE image's short edge (masks live in source space) — rescale when cropped.
        let frac = distPx / min(rect.width, rect.height)
        withMask(id) { $0.radius = min(1.2, max(0.05, Double(frac) * framedToSourceScale)) }
    }

    /// How much smaller the framed (post-straighten, post-crop) image is than the source, on its
    /// short edge. One definition, because the resize and the drawing must agree: they did not,
    /// and the circle disagreed with the effect by about 23% at 15° of straighten.
    var framedToSourceScale: Double {
        let framed = framedExtent, source = proxyCI?.extent ?? framed
        guard min(source.width, source.height) > 0 else { return 1 }
        return Double(min(framed.width, framed.height) / min(source.width, source.height))
    }
    /// Rotate a linear mask so its gradient direction points at the dragged handle.
    func rotateLinear(_ id: UUID, handleAt p: CGPoint, in rect: CGRect) {
        guard let m = userMasks.first(where: { $0.id == id }) else { return }
        let c = normToView(m.cx, m.cy, in: rect)
        let ang = atan2(p.x - c.x, -(p.y - c.y)) * 180 / .pi   // 0° = up
        withMask(id) { $0.angle = (ang < 0 ? ang + 360 : ang) }
    }

    /// The user's saved mask presets, loaded once and written through on every change.
    var customMaskPresets: [MaskPreset] = MaskPresetStore.load()

    /// Start a mask from a preset — an ordinary mask wearing the preset's settings and name.
    func addPresetMask(_ preset: MaskPreset) {
        let m = preset.instantiate()
        userMasks.append(m)
        selectedUserMaskId = m.id
        showMaskOverlay = true
        onEdit()
        statusMessage = "\(preset.name) added — tune it like any other mask"
    }

    /// Name and keep the current mask's settings. An AppKit alert rather than a SwiftUI sheet for
    /// the same reason the panel accessories are AppKit: it is modal, tiny, and needs a first
    /// responder, and that is what NSAlert is for.
    func promptSaveMaskPreset(_ mask: UserMaskVM) {
        guard MaskPreset.isCapturable(mask.kind) else { return }
        let alert = NSAlert()
        alert.messageText = "Save as preset"
        alert.informativeText = "These settings become a reusable starting point in the preset "
            + "menu, stored on this Mac."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
        field.stringValue = mask.name ?? ""
        field.placeholderString = "Preset name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            statusMessage = "A preset needs a name — nothing was saved"
            return
        }
        customMaskPresets.append(.capturing(mask, name: name))
        MaskPresetStore.save(customMaskPresets)
        statusMessage = "Saved “\(name)” — it's in the preset menu now"
    }

    func deleteMaskPreset(_ id: UUID) {
        guard let removed = customMaskPresets.first(where: { $0.id == id }) else { return }
        customMaskPresets.removeAll { $0.id == id }
        MaskPresetStore.save(customMaskPresets)
        statusMessage = "Removed the “\(removed.name)” preset"
    }

    /// Add a hand-drawn gradient mask, centred, with a gentle starting darken so the user sees it.
    func addUserMask(_ kind: UserMaskVM.Kind) {
        var m = UserMaskVM(kind: kind)
        m.exposure = -0.6
        if kind == .colorRange { m.selCenter = 0.0; m.selRange = 0.1 }    // reds by default
        if kind == .luminance { m.selCenter = 0.78; m.selRange = 0.2 }    // highlights by default
        if kind == .skin { m.selCenter = 0.06; m.selRange = 0.06; m.selSoftness = 0.05; m.exposure = 0.3 }
        if kind == .background { m.exposure = -0.5 }   // darken the background by default
        if kind == .subject || kind == .object { m.exposure = 0.3 }   // an object: usually lifted
        userMasks.append(m)
        selectedUserMaskId = m.id                      // show its canvas handles
        // Shown once, on CREATION only. A mask you cannot see when it appears looks broken —
        // but re-selecting an existing one used to turn the overlay back on too, which is why it
        // felt like it could not be dismissed. Turn it off and it stays off until you make
        // another mask.
        showMaskOverlay = true
        if kind == .brush { paintingMaskId = m.id }    // brush: start painting right away
        // Same idea for the wand, and it matters more: an unseeded wand defaults to the middle of
        // the frame, so it would appear having already grabbed whatever happens to be at dead
        // centre. Arming it means the first thing that happens is the photographer pointing.
        if kind == .wand { seedingMaskId = m.id }
        // And an object mask is nothing but taps, so it too starts listening — and starts Apple's
        // model loading while the photographer aims.
        if kind == .object { tappingMaskId = m.id; prepareObjectSelection() }
        onEdit()
    }

    /// Move a mask up or down the stack.
    ///
    /// Order is not cosmetic: `activeMasks()` hands the renderer the array as it stands and each
    /// mask composites over the result of the ones before it, so two overlapping masks give a
    /// different photograph depending which is on top. The stack was therefore already meaningful
    /// and simply not adjustable — you got creation order and nothing else.
    func moveUserMask(_ id: UUID, by offset: Int) {
        guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
        let j = i + offset
        guard j >= 0, j < userMasks.count else { return }
        userMasks.swapAt(i, j)
        onEdit()
    }

    func removeUserMask(_ id: UUID) {
        userMasks.removeAll { $0.id == id }
        if paintingMaskId == id { paintingMaskId = nil }
        if tappingMaskId == id { tappingMaskId = nil }
        onEdit()
    }

    /// The Binding a mask card edits through — by IDENTITY, never by position.
    ///
    /// `ForEach($userMasks)`'s element bindings are index-backed, and a TextField flushing a
    /// pending rename in the same layout pass that removed its mask read `userMasks[i]` out of
    /// bounds — an EXC_BREAKPOINT in the owner's first minutes with the build (SystemTextField's
    /// value action fires during NSHostingView.layout, after the delete has landed). By identity,
    /// a read of a departed mask serves the caller's fallback copy — harmless, the card is on its
    /// way out — and a write to one is dropped rather than trapped on.
    ///
    /// `assumeIsolated`, not a hop: Bindings are only ever touched on the main thread, and the
    /// closures themselves are nonisolated — the same shape, for the same reason, as the save
    /// panel's name correction.
    nonisolated func userMaskBinding(fallback m: UserMaskVM) -> Binding<UserMaskVM> {
        Binding(
            get: { MainActor.assumeIsolated {
                self.userMasks.first(where: { $0.id == m.id }) ?? m
            } },
            set: { new in MainActor.assumeIsolated {
                guard let i = self.userMasks.firstIndex(where: { $0.id == m.id }) else { return }
                self.userMasks[i] = new
            } })
    }

    func clearStrokes(_ id: UUID) {
        guard let i = userMasks.firstIndex(where: { $0.id == id }) else { return }
        userMasks[i].stamps = []; onEdit()
    }

    /// Paint a brush dab at a point in the preview area. `loc` is in the preview view's coordinate
    /// space (which is padded by `pad`); we back out the aspect-fit letterboxing to get normalised
    /// image coordinates, then drop a stamp. Throttled by distance so a stroke isn't thousands of
    /// stamps.
    func paintAt(_ loc: CGPoint, container: CGSize, pad: CGFloat = 24) {
        guard let pid = paintingMaskId,
              let idx = userMasks.firstIndex(where: { $0.id == pid }) else { return }
        // Use the SHARED mapping so painting honours zoom, pan, and straighten exactly like the
        // on-canvas handles do. (It used to do its own letterbox math and ignored all three.)
        let rect = imageRect(in: container, pad: pad)
        guard rect.width > 0, rect.height > 0 else { return }
        let framedX = (loc.x - rect.minX) / rect.width
        let framedY = (loc.y - rect.minY) / rect.height
        guard framedX >= 0, framedX <= 1, framedY >= 0, framedY <= 1 else { return }
        let (nx, ny) = viewToNorm(loc, in: rect)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }
        // Spacing between dabs: about a third of the brush radius, so consecutive stamps overlap
        // heavily and their soft edges union into one continuous shape. Scaled by zoom, since a
        // screen-inch covers less of the image the further in you are.
        let minStep = brushRadius * 0.33 / max(1, zoom)

        // Round to 4 decimals: sub-pixel even on a 9504 px export, and it keeps the sidecar (and
        // every undo snapshot) compact — stamps are the one recipe field that grows with use.
        func r4(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }
        func stamp(_ x: Double, _ y: Double) {
            userMasks[idx].stamps.append(
                BrushStamp(x: r4(x), y: r4(y), radius: r4(brushRadius), hardness: 0.6,
                           erase: brushErases))
        }

        guard let last = userMasks[idx].stamps.last else {
            stamp(nx, ny); onEdit(); return
        }

        // THE STROKE IS INTERPOLATED, and this is what "the brush adds rough dots" was. A drag
        // gesture reports a position per screen refresh, so a quick stroke can travel several brush
        // widths between two reports. The old code stamped only where the pointer WAS and threw away
        // anything closer than one step — which correctly avoided piling dabs on one spot, and did
        // nothing at all about the gaps between distant ones. Paint slowly and it looked continuous;
        // paint at any speed and it was a row of discs.
        //
        // So walk the line from the previous dab to this one, placing a dab every step. The throttle
        // survives as the first case below: nearer than one step, there is nothing to add.
        let dx = nx - last.x, dy = ny - last.y
        let distance = (dx * dx + dy * dy).squareRoot()
        if distance < minStep { return }

        // Bounded. A pointer that jumps the width of the image — a stylus lifted and set down, or a
        // window dragged across a second display — must not enqueue thousands of dabs and stall the
        // bake. Past the cap the stroke is left broken, which is honest and recoverable, where a
        // frozen app is neither.
        let steps = min(64, max(1, Int((distance / minStep).rounded(.down))))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            stamp(last.x + dx * t, last.y + dy * t)
        }
        onEdit()
    }

    /// The masks to render: the candidate's masks (minus any switched off, scaled to strength),
    /// plus the user's hand-drawn gradient masks.
    private func activeMasks() -> [Mask]? {
        var ms = baseMasks.compactMap { m -> Mask? in
            guard maskEnabled[m.id] ?? true else { return nil }
            var m = m
            m.opacity = Self.clampStep((maskStrength[m.id] ?? m.opacity * 100) / 100, 0...1, 0.01)
            // Whatever the user has dialled in for this mask overrides the engine's proposal.
            // Absent = untouched, so the engine's own values stand.
            if let edited = maskAdjustments[m.id] { m.adjustments = edited }
            if let f = maskFeather[m.id] { m.feather = f }
            if let t = maskTightness[m.id] { m.tightness = t }
            if let inv = maskInvert[m.id] { m.invert = inv }
            return m
        }
        ms += userMasks.map { $0.toMask() }
        return ms.isEmpty ? nil : ms
    }

    /// What the overlay should show, decided on the actor from the selection alone — no pixels.
    ///
    /// The overlay's BITMAP used to be computed here too, on the main actor, on every render tick:
    /// that meant baking the brush (`createCGImage`) and growing the wand (`RegionGrow`, a software
    /// raster) in front of the render, and then doing both again inside the render job, which
    /// overwrote the first result on landing. The comment on `updateActiveRecipe` said the bakes had
    /// moved into the job; they had, for the render, and not for the overlay. Now only this cheap
    /// description is taken on the actor and `overlayMask` turns it into pixels in the job, from the
    /// bitmaps the job has just baked.
    struct OverlayRequest: @unchecked Sendable {
        /// The selected hand-drawn mask, as the renderer sees it.
        var userMask: Mask?
        /// Or the selected automatic one, with the panel's settings for it.
        var auto: (id: String, invert: Bool, feather: Double, tightness: Double)?
    }

    private func overlayRequest() -> OverlayRequest? {
        if let mid = selectedUserMaskId, let userMask = userMasks.first(where: { $0.id == mid }) {
            return OverlayRequest(userMask: userMask.toMask(), auto: nil)
        }
        // An AUTO mask, now that the selection can name one.
        if case .auto(let id) = selectedMask {
            return OverlayRequest(userMask: nil,
                                  auto: (id, maskInvert[id] ?? false, maskFeather[id] ?? 0, maskTightness[id] ?? 0))
        }
        // NO FALLBACK, deliberately. This used to answer "the first enabled auto mask" and then
        // "the first hand-drawn one" when nothing was selected, which is how the sky ended up
        // covered in red that nothing could edit and nothing could turn off. Nothing selected now
        // means nothing drawn, so the overlay always answers to something the user can point at.
        return nil
    }

    /// The overlay's pixels, in the render job. `bitmaps` are the ones the job baked for the render
    /// itself — auto masks, brush strokes and wand regions — so nothing is baked twice.
    nonisolated static func overlayMask(_ request: OverlayRequest, bitmaps: [String: CIImage],
                                        proxy: CIImage)
        -> (bitmap: CIImage, invert: Bool, feather: Double, tightness: Double)? {
        let extent = proxy.extent
        if let maskStruct = request.userMask {
            var bitmap: CIImage? = nil
            if let stamps = maskStruct.stamps, !stamps.isEmpty {
                bitmap = bitmaps[maskStruct.id] ?? Renderer.brushMask(stamps, extent: extent)
            } else if let shape = maskStruct.shape {
                bitmap = Renderer.gradientMask(shape, extent: extent)
            } else if let sel = maskStruct.selection, let cube = SelectionMask.makeData(sel) {
                bitmap = proxy.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                    "inputCubeDimension": SelectionMask.dimension,
                    "inputCubeData": cube,
                    "inputColorSpace": ImageWriter.outputColorSpace
                ]).cropped(to: extent)
            } else if let seed = maskStruct.region {
                bitmap = bitmaps[maskStruct.id]
                    ?? RegionGrow.mask(in: proxy, seed: CGPoint(x: seed.x, y: seed.y),
                                       tolerance: seed.tolerance, softness: seed.softness)
            } else if maskStruct.segment != nil {
                bitmap = bitmaps[maskStruct.id]      // the renderer's rule: its own, or nothing
            } else {
                bitmap = bitmaps[maskStruct.id] ?? bitmaps[maskStruct.type]
            }
            guard var b = bitmap else { return nil }
            // The red must show what the mask will EDIT. The renderer narrows a refined mask
            // (skin = the subject ∩ skin hues) before applying its adjustments — but this overlay
            // skipped the refinement, so a Skin mask painted the entire person and was reported as
            // "the same as the person mask". The pixels it edited were right all along; the pixels
            // it CLAIMED were wrong.
            if let refine = maskStruct.refine, let cube = SelectionMask.makeData(refine) {
                let selected = proxy.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                    "inputCubeDimension": SelectionMask.dimension,
                    "inputCubeData": cube,
                    "inputColorSpace": ImageWriter.outputColorSpace
                ]).cropped(to: extent)
                b = selected.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: b])
            }
            return (b, maskStruct.invert, maskStruct.feather, maskStruct.tightness ?? 0)
        }
        if let auto = request.auto, let b = bitmaps[auto.id] {
            return (b, auto.invert, auto.feather, auto.tightness)
        }
        return nil
    }

    /// The scene read currently in flight, so opening a newer photo can cancel it. See the
    /// perceive site in `loadPhoto` — an actor queues reads, and only cancellation stops an
    /// abandoned one from spending real seconds ahead of the photo on screen.
    @ObservationIgnored private var perceiveTask: Task<Perception, Error>?

    /// The content hash being computed in the background, so the two things that actually want it can
    /// wait for it rather than record a blank. See the deferred hash in `loadPhoto`.
    @ObservationIgnored private var hashTask: Task<Void, Never>?

    /// The photograph's `sha256:…` identity, waiting for the background hash if it is still running.
    ///
    /// Only ever awaited from inside a `Task` that is already off the critical path — recording a
    /// pick, saving an edit. Never from anything that draws.
    private func resolvedImageId() async -> String? {
        if !imageId.isEmpty { return imageId }
        await hashTask?.value
        return imageId.isEmpty ? nil : imageId
    }

    /// The last rendered proxy (for the histogram + the debounced craft check). Lives on
    /// `preview` for the reason given there.
    @ObservationIgnored private var craftToken = 0

    /// Baked brush strokes, keyed by mask id, with the stamp count they were baked at. Compositing
    /// a long stroke costs O(stamps) *per render* (18 ms at 1200 stamps — worse than the whole rest
    /// of the pipeline), so it's flattened to a concrete bitmap once and reused until it changes.
    @ObservationIgnored private var brushCache: [UUID: (count: Int, image: CIImage)] = [:]

    /// Pre-baked preview bitmaps for the user's brush masks, to hand the renderer.
    /// Grown wand regions, keyed by mask id, with the seed they were grown from.
    ///
    /// The renderer can regrow a wand from its seed alone — it has to, or the mask would be missing
    /// from every export — but doing that on every render means a flood fill per frame of a slider
    /// drag, which is the shape of the problem the brush already had (18 ms per render at 1200
    /// stamps, worse than the whole rest of the pipeline). `Renderer` prefers a supplied bitmap over
    /// regrowing, so the preview hands one over and pays for the fill only when the seed or the
    /// tolerance actually changes.
    ///
    /// Keyed on the SEED, not a counter: the two things that change it are a click and a tolerance
    /// drag, and both must invalidate. Note this is by analogy with the brush's measured cost rather
    /// than a fresh measurement of the fill — if the wand ever feels slow, measure before tuning.
    @ObservationIgnored private var wandCache: [UUID: (seed: RegionSeed, image: CIImage)] = [:]

    /// Pre-grown regions for the user's wand masks, to hand the renderer.
    /// The wand masks, grown. Pure for the same reason as `bakeBrush`.
    nonisolated static func bakeWand(masks: [UserMaskVM], cache: [UUID: (seed: RegionSeed, image: CIImage)],
                                     extent: CGRect, source: CIImage)
        -> (out: [String: CIImage], cache: [UUID: (seed: RegionSeed, image: CIImage)]) {
        var cache = cache
        var out: [String: CIImage] = [:]
        var live = Set<UUID>()
        for m in masks where m.kind == .wand {
            live.insert(m.id)
            let seed = RegionSeed(x: m.cx, y: m.cy, tolerance: m.wandTolerance,
                                  softness: m.wandSoftness)
            if let hit = cache[m.id], hit.seed == seed {
                out[m.id.uuidString] = hit.image
                continue
            }
            // A miss is left OUT of the dictionary rather than cached as an empty image: the
            // renderer then falls through to growing it itself, which on a different extent may
            // well succeed. Caching "nothing" here would make a wand that missed at preview size
            // stay missing at export size.
            guard let grown = RegionGrow.mask(in: source, seed: CGPoint(x: m.cx, y: m.cy),
                                              tolerance: m.wandTolerance,
                                              softness: m.wandSoftness) else { continue }
            let placed = grown.transformed(by: CGAffineTransform(
                scaleX: extent.width / grown.extent.width,
                y: extent.height / grown.extent.height))
            cache[m.id] = (seed, placed)
            out[m.id.uuidString] = placed
        }
        cache = cache.filter { live.contains($0.key) }
        return (out, cache)
    }

    /// Object masks segmented on the canvas proxy, per mask and newest last, each with the taps it
    /// came from. A few are kept so ⌘Z back through a run of taps is instant rather than a Vision
    /// pass a step; a nil image is Vision finding nothing, remembered so it is not asked again on
    /// every render. The open photograph's only (`objectCacheURL`).
    @ObservationIgnored private var objectCache: [UUID: [(seed: SegmentSeed, image: CIImage?)]] = [:]
    @ObservationIgnored private var objectCacheURL: URL?
    @ObservationIgnored private var objectJobInFlight = false

    /// The object masks the canvas has, by mask id, for the renderer. While new taps are being
    /// segmented the previous selection stands in, so a tap does not blink the edit off and on.
    /// Export uses none of this: it segments again from the taps (`LocalMasks.measureForDelivery`).
    private func objectBitmaps() -> [String: CIImage] {
        guard objectCacheURL == loadedURL else { return [:] }
        var out: [String: CIImage] = [:]
        for m in userMasks where m.kind == .object && !m.objectInclude.isEmpty {
            guard let entries = objectCache[m.id] else { continue }
            let seed = m.objectSeed
            let image = entries.last(where: { $0.seed == seed }).map { $0.image } ?? entries.last?.image
            if let image { out[m.id.uuidString] = image }
        }
        return out
    }

    /// The segmentation bitmaps plus the tapped objects — what a render of the EDIT is handed.
    private var canvasMaskBitmaps: [String: CIImage] {
        proxyMaskBitmaps.merging(objectBitmaps()) { _, tapped in tapped }
    }

    /// Segment the first object mask whose taps have no selection yet, and re-render when it lands —
    /// which comes back here for the next. Called on every render, so a tap, an undo, a redo and a
    /// reopened edit all arrive without a hook of their own. One at a time, on the Vision lane.
    private func refreshObjectMasks() {
        if objectCacheURL != loadedURL { objectCache = [:]; objectCacheURL = loadedURL }
        let live = Set(userMasks.map(\.id))
        objectCache = objectCache.filter { live.contains($0.key) }
        guard let pending = userMasks.first(where: { m in
            m.kind == .object && !m.objectInclude.isEmpty
                && objectCache[m.id]?.contains(where: { $0.seed == m.objectSeed }) != true
        }) else { return }
        switch objectSelection {
        case .notPrepared: prepareObjectSelection(); return
        case .unsupported, .preparing, .failed: return
        case .ready: break
        }
        guard !objectJobInFlight, let proxy = proxyCI, let url = loadedURL else { return }
        objectJobInFlight = true
        segmentingObject = true
        let id = pending.id, seed = pending.objectSeed
        let input = ImageBox(image: proxy)
        Task { [weak self] in
            // On the proxy as decoded, not the edit — the photograph that was clicked, the wand's rule.
            let found = await Offload.run(.vision) { () -> ObjectMaskResult in
                ObjectMaskResult(image: ObjectSegmentation.mask(for: seed, in: input.image))
            }
            guard let self else { return }
            self.objectJobInFlight = false
            self.segmentingObject = false
            // A photograph left while Vision worked keeps nothing; the next one may have its own.
            guard self.loadedURL == url, self.objectCacheURL == url else {
                self.refreshObjectMasks()
                return
            }
            self.objectCache[id] = Array(((self.objectCache[id] ?? []) + [(seed, found.image)]).suffix(8))
            if found.image == nil {
                self.statusMessage = "Nothing to select there — try nearer the middle of the object."
            }
            self.updateActiveRecipe()
        }
    }

    /// A segmentation crossing back from the Vision lane. Same promise as `ImageBox`.
    private struct ObjectMaskResult: @unchecked Sendable { let image: CIImage? }

    private func wandBitmaps(extent: CGRect, source: CIImage) -> [String: CIImage] {
        let grown = Self.bakeWand(masks: userMasks, cache: wandCache, extent: extent, source: source)
        wandCache = grown.cache
        return grown.out
    }

    /// The brush masks, baked. Pure: the caller's cache in, the updated cache out, so this can
    /// run on the render lane (see `updateActiveRecipe`) as well as on the actor.
    nonisolated static func bakeBrush(masks: [UserMaskVM], cache: [UUID: (count: Int, image: CIImage)],
                                      extent: CGRect, context: CIContext)
        -> (out: [String: CIImage], cache: [UUID: (count: Int, image: CIImage)]) {
        var cache = cache
        var out: [String: CIImage] = [:]
        var live = Set<UUID>()
        for m in masks where m.kind == .brush && !m.stamps.isEmpty {
            live.insert(m.id)
            if let hit = cache[m.id], hit.count == m.stamps.count {
                out[m.id.uuidString] = hit.image
                continue
            }
            // INCREMENTAL. The cache keys on stamp count, so every new dab invalidated it and the
            // WHOLE stroke was re-composited — `Renderer.brushMask` is O(stamps), measured at
            // 18 ms for 1200 of them, and this runs on the main actor from `updateActiveRecipe`.
            // So the cost was 18 ms *per dab* near the end of a long stroke, and the stroke got
            // slower the longer you painted: O(N²) over a gesture, which is the shape of a brush
            // that feels fine for two seconds and then drags.
            //
            // Only the new stamps need compositing, over the bitmap already baked.
            //
            // The new dabs are laid OVER the previous bake by `brushMask` itself rather than
            // composited beside it and unioned afterwards. That union was correct only while every
            // dab added: it takes the max of the two halves, so an erase in the new dabs would be
            // a dark patch in a lighten blend and vanish without trace — the stroke would look
            // right while painting and wrong on the next render, which is the worst way for it to
            // be wrong.
            let baked = cache[m.id]
            let grew = baked.map { m.stamps.count > $0.count } ?? false
            let fresh = grew ? Array(m.stamps.suffix(m.stamps.count - (baked?.count ?? 0))) : m.stamps
            guard let composited = Renderer.brushMask(fresh, extent: extent,
                                                      over: grew ? baked?.image : nil) else { continue }
            guard let cg = context.createCGImage(composited, from: extent) else { continue }
            let flat = CIImage(cgImage: cg)          // concrete — breaks the O(N) filter chain
            cache[m.id] = (m.stamps.count, flat)
            out[m.id.uuidString] = flat
        }
        cache = cache.filter { live.contains($0.key) }   // drop deleted/cleared masks
        return (out, cache)
    }

    private func brushBitmaps(extent: CGRect) -> [String: CIImage] {
        let baked = Self.bakeBrush(masks: userMasks, cache: brushCache, extent: extent, context: context)
        brushCache = baked.cache
        return baked.out
    }

    /// The craft check's inputs, crossing to a background task. Same reasoning as `RenderInput`:
    /// CIImage is documented thread-safe but not Sendable on the SDK CI builds against.
    private struct MeasuredFrame: @unchecked Sendable {
        let image: CIImage
        let condition: Condition?
    }

    /// Moves the thread-safe-but-not-Sendable Core Image inputs across the concurrency boundary.
    /// CIContext/CIImage are documented thread-safe, so this is sound.
    private struct RenderInput: @unchecked Sendable {
        let recipe: Recipe; let proxy: CIImage; let bitmaps: [String: CIImage]
    }
    private struct RenderOutput: @unchecked Sendable {
        let ci: CIImage; let cg: CGImage?
        /// The histogram of those pixels, read where the pixels are. It used to be read in
        /// `HistogramView.body` — a Core Image render, on the main thread, waiting on a GPU that
        /// the preview render and the model were already using. Sampled during an automated drag:
        /// 68% of main-thread time was that wait. The view now draws numbers it is handed.
        let histogram: HistogramView.Reading?
        /// The brush and wand caches as the bake left them — see `MaskBakeInput`.
        let brushCache: [UUID: (count: Int, image: CIImage)]
        let wandCache: [UUID: (seed: RegionSeed, image: CIImage)]
    }
    /// What the render job needs to bake the hand-made masks itself: the masks, the two caches
    /// as they stand, and the segmentation bitmaps to merge them over. Boxed like `RenderInput`.
    private struct MaskBakeInput: @unchecked Sendable {
        let masks: [UserMaskVM]
        let brushCache: [UUID: (count: Int, image: CIImage)]
        let wandCache: [UUID: (seed: RegionSeed, image: CIImage)]
        let base: [String: CIImage]
    }
    /// The two things the detached render captures that the SDK cannot always vouch for: a
    /// CIContext, and the overlay bitmap. Both are Sendable on the macOS 27 SDK and neither is
    /// on the one CI builds against, where capturing them directly makes the closure itself
    /// non-Sendable — which no @preconcurrency import can reach. Boxing them says once, in one
    /// place, what is already true: the context is thread-safe and the bitmap is immutable.
    private struct RenderSideload: @unchecked Sendable {
        let ctx: CIContext
        let overlay: OverlayRequest?
    }
    @ObservationIgnored private var renderInFlight = false
    @ObservationIgnored private var renderDirty = false

    /// Build the recipe (fast, on the main thread — export always sees the latest), then hand the
    /// GPU render + read-back to a background task so the UI thread stays free while you drag. Only
    /// one render runs at a time; newer edits coalesce so we never queue a backlog of stale frames.
    private func updateActiveRecipe() {
        guard let selectedId = selectedCandidateId,
              let candidate = candidates.first(where: { $0.id == selectedId }),
              let proxy = proxyCI else { return }
        var finalRecipe = candidate.baseRecipe
        finalRecipe.global = edit                       // absolute manual values
        finalRecipe.masks = activeMasks()
        finalRecipe.heal = healSpots.isEmpty ? nil : healSpots
        finalRecipe.geometry = straighten != 0
            ? Geometry(rotateDeg: straighten, crop: nil, lensCorrection: false) : nil
        finalRecipe.hsl = hsl.isEmpty ? candidate.baseRecipe.hsl : hsl
        // The look's structured limbs, by the same absolute-if-present rule as
        // `LookPreset.applied(to:)`. Mono is the active look's or none — a look is the only
        // source of a conversion. The curve is `LookPreset.curve(composedOnto:)`'s rule, not a
        // copy of it: a look with its own curve owns the tone character, and a mono look without
        // one keeps the candidate's luma curve but not its per-channel grade — which otherwise
        // lands on the grey print as a split tone. The look's `hsl` is deliberately NOT read here:
        // `applyLook` copied it into the editable `hsl` state above, which the user may have
        // tuned since.
        finalRecipe.blackAndWhite = activeLook?.mono
        if let activeLook { finalRecipe.curve = activeLook.curve(composedOnto: candidate.baseRecipe.curve) }
        self.activeRecipe = finalRecipe
        refreshObjectMasks()

        if renderInFlight { renderDirty = true; return }
        renderInFlight = true
        // The brush and wand masks are baked INSIDE the render job below, not here. A wand drag
        // re-grows its region on every tick and a brush stroke composites on every dab, and both
        // ran on the main thread in front of the render. They need the masks and their caches,
        // which cross in a box like everything else in the job and come back updated with it.
        let bake = MaskBakeInput(masks: userMasks, brushCache: brushCache, wandCache: wandCache,
                                 base: canvasMaskBitmaps)
        let input = RenderInput(recipe: finalRecipe, proxy: proxy, bitmaps: [:])
        // Which photo these pixels are of. A render started before a photo switch can still land
        // after it; tagged, that frame is ignored instead of being shown under the new photo's name.
        let renderedURL = loadedURL
        // SUPPRESSED WHILE ADJUSTING. The overlay is composited into the preview at 0.6 opacity,
        // so while it is up you are grading a photograph you cannot see — drag Exposure and the
        // red is what changes. Reported exactly that way: "if I use a slider, I can't really tell
        // what has changed".
        //
        // The two things the overlay is for are opposites. Placing a mask needs the shape visible;
        // adjusting one needs the picture visible. So it stays up for the first and gets out of
        // the way for the second, and comes back on its own when you let go.
        let showOverlay = showMaskOverlay && !isAdjustingMaskTone
        let side = RenderSideload(ctx: context, overlay: showOverlay ? overlayRequest() : nil)
        Task.detached(priority: .userInitiated) {
            let renderStart = Date()
            // The render itself is on the render lane at interactive QoS — a slider is being
            // dragged — and this task only waits for it. See `Offload`.
            let out = await Offload.run(.render, qos: .userInteractive) { () -> RenderOutput in
                let extent = input.proxy.extent
                let brush = AppState.bakeBrush(masks: bake.masks, cache: bake.brushCache,
                                               extent: extent, context: side.ctx)
                let wand = AppState.bakeWand(masks: bake.masks, cache: bake.wandCache,
                                             extent: extent, source: input.proxy)
                let bitmaps = bake.base
                    .merging(brush.out) { _, baked in baked }
                    .merging(wand.out) { _, grown in grown }
                let rendered = Renderer.render(input.proxy, with: input.recipe, maskBitmaps: bitmaps)
                let photoCG = side.ctx.createCGImage(rendered, from: rendered.extent)
                let concrete = photoCG.map { CIImage(cgImage: $0) } ?? rendered
                // THE OVERLAY IS FOR THE EYE, NEVER FOR THE INSTRUMENTS. It used to be composited
                // into `rendered` before anything was measured, so the histogram and the craft check
                // both read a photograph with 60% red laid over the selected mask. Reported as the
                // "strong colour cast" warning coming back, Fix button and all, the moment a Vehicle
                // mask was selected on a frame whose cast had already been fixed — and Fix would
                // then have corrected the real photograph against a red that was never in it. So
                // the photograph is rasterised and measured first, and the overlay goes on top of
                // those finished pixels for display only.
                var shownCG = photoCG
                if let request = side.overlay,
                   let ov = AppState.overlayMask(request, bitmaps: bitmaps, proxy: input.proxy) {
                    let shown = Renderer.renderMaskOverlay(concrete, maskBitmap: ov.bitmap, invert: ov.invert, feather: ov.feather, tightness: ov.tightness, opacity: 0.6)
                    shownCG = side.ctx.createCGImage(shown, from: shown.extent)
                }
                return RenderOutput(ci: concrete, cg: shownCG, histogram: HistogramReader.read(concrete),
                                    brushCache: brush.cache, wandCache: wand.cache)
            }
            // PUBLISH THE PIXELS, NOT THE RECIPE FOR THEM. `rendered` is a lazy CIImage — a filter
            // graph — and handing that to the UI means everything that later reads it re-runs the
            // whole chain, on whichever thread asks. Two things ask, and both ask on the main one:
            // the histogram redraws inside a SwiftUI Canvas closure, and the craft check measures
            // the frame 200 ms after the last edit. So each of them paid for a fresh render of the
            // proxy — noise reduction, masks, exposure fusion and all — every time the window drew.
            //
            // Measured on a 61 MB Sony ARW: an automated 600-step drag that should take 10 seconds
            // took 410, with the main thread unavailable 100% of the time in stalls of ~750 ms.
            // The GPU was never the problem; the main thread was rendering.
            //
            // `cg` has already been rasterised for the preview, so wrapping it costs nothing and
            // gives every downstream reader concrete 8-bit pixels. The craft measurements are 8-bit
            // regardless — `ImageStatistics` samples through `rgba8Sampled` — so nothing that was
            // being measured changes.
            let renderMs = Date().timeIntervalSince(renderStart) * 1000
            await MainActor.run {
                MainWork.record("render (detached)", ms: renderMs)
                // The caches the bake updated, back on the actor. Keyed by mask id, so an entry
                // for a mask that has since gone is dropped by the next bake's `live` filter.
                self.brushCache = out.brushCache
                self.wandCache = out.wandCache
                // Only for the photograph still open. `preview.active` is tagged with its URL and
                // the view ignores a stale one; these two are not, and a render that landed after
                // a photo switch used to put the old frame's histogram under the new frame's name
                // until its own first render arrived.
                if renderedURL == self.loadedURL {
                    self.preview.lastRenderedCI = out.ci
                    self.preview.histogram = out.histogram
                }
                if let cg = out.cg, let renderedURL {
                    self.preview.active = TaggedPreview(url: renderedURL,
                                                image: NSImage(cgImage: cg, size: .zero))
                }
                self.renderInFlight = false
                self.scheduleCraftCheck()
                // DELIBERATELY NOT CALLING `scheduleFineRender()`. See the note on it: rendering the
                // canvas at a higher resolution changes how the edit LOOKS, because two filters in
                // the detail pass are not resolution-scaled. Off until the eval harness says the
                // numbers hold — CLAUDE.md: whether an edit looks good is not a judgment call.
                if self.renderDirty { self.renderDirty = false; self.updateActiveRecipe() }
            }
        }
    }

    // MARK: - Seeing the photograph properly

    /// The long edge of the image the canvas is actually shown, once you stop touching things.
    ///
    /// 1200 px — the interactive proxy — is smaller than the canvas it is drawn into. On a 1432-point
    /// window the photograph gets roughly 945 points, which on a Retina display is about 1890 real
    /// pixels, so the proxy was being **upscaled by half again before anyone zoomed at all**. Hide the
    /// edit panel and the canvas gets bigger, which makes it worse. Reported as "hard to see photos
    /// true quality at times" and "not enough quality", and both were literally true.
    ///
    /// 2880 covers a full-screen canvas on a Retina display with headroom for a little zoom.
    /// `docs/ARCHITECTURE.md` has said "~2048px working" since the beginning while the code used
    /// 1200, so this direction is the documented intent rather than a departure from it.
    static let displayMaxEdge = 2880

    /// A higher-resolution copy of the photograph, **for looking at and never for measuring**.
    ///
    /// Built lazily, on the first fine render after a photo opens, so opening a photograph costs
    /// exactly what it did before. Roughly 22 MB materialised; held for the open frame only and
    /// dropped on switch.
    @ObservationIgnored private var displayCI: CIImage?
    @ObservationIgnored private var displayCIURL: URL?
    @ObservationIgnored private var fineToken = 0

    /// Re-render the frame at display resolution once the user stops interacting.
    ///
    /// **WRITTEN, MEASURED, AND CURRENTLY NOT CALLED.** Kept because the diagnosis is worth more than
    /// the code, and the fix it needs is specific.
    ///
    /// The idea is sound and standard: 1200 px while you drag a slider, real quality when you let go.
    /// The canvas genuinely is upscaling — 1200 px into roughly 1890 real pixels on a Retina window,
    /// and worse once the edit panel is hidden — so the softness people report is real, and this
    /// removes it.
    ///
    /// **It also changes how the edit looks, which is why it is off.** `Renderer`'s detail pass is
    /// *mostly* resolution-independent by design: `clarityRadius(for:)` scales clarity, texture and the
    /// sharpen radius to the shorter edge, and every mask works in fractions of `minEdge`. Two things
    /// do not scale:
    ///
    /// - `CINoiseReduction`'s `inputNoiseLevel`, which is an absolute figure
    /// - the `CIMedianFilter` chroma pass, which is a fixed 3×3 neighbourhood
    ///
    /// At 2880 px both smooth a smaller *fraction* of the frame than they do at 1200 px, so the picture
    /// comes back grittier. Reported immediately, on an overcast ISO 100 beach frame, as "the natural
    /// edit no longer looks natural" — which it did not.
    ///
    /// This is a **pre-existing disagreement between the preview and the export**, not one this
    /// function invented: the export renders at 9504 px and has always had proportionally weaker noise
    /// reduction than the 1200 px preview promised. This moved the preview along that same axis and in
    /// doing so made a long-standing discrepancy visible.
    ///
    /// **What it needs before switching on:** make those two filters scale with the image the way
    /// `clarityRadius` does, then prove it against the corpus with the eval harness
    /// (`docs/EVALUATION.md`) — preview, fine render and export must agree at three resolutions. That
    /// is a change to how every edit looks, so it is an eval-harness question and not a judgment call
    /// (CLAUDE.md, "What to do when stuck").
    private func scheduleFineRender() {
        fineToken += 1
        let token = fineToken
        // Long enough that a slider drag never triggers one mid-gesture; short enough to feel like
        // the picture simply sharpens when you let go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.fineRender(token: token)
        }
    }

    private func fineRender(token: Int) {
        guard fineToken == token, let url = loadedURL, let recipe = activeRecipe,
              let proxy = proxyCI, let fullRes = fullResCI else { return }
        // NOT WHILE A MASK OVERLAY IS UP, and not while painting. The red overlay is for placing a
        // mask, which is the one activity that wants the shape rather than the picture — and a
        // second render arriving underneath a brush stroke is a flicker in the middle of a gesture.
        guard !(showMaskOverlay && selectedMask != nil), paintingMaskId == nil,
              seedingMaskId == nil, tappingMaskId == nil, !pickingInstance else { return }
        // Nothing to gain when the proxy already holds every pixel the file has: a small JPEG, or a
        // frame whose long edge is under the interactive size. Never upscale to look sharper.
        let native = max(fullRes.extent.width, fullRes.extent.height)
        guard native > max(proxy.extent.width, proxy.extent.height) + 1 else { return }

        let target = min(Self.displayMaxEdge, Int(native.rounded()))
        let cached = displayCIURL == url ? displayCI : nil
        // The masks scale from the interactive extent to the display extent — the SAME operation
        // that already takes them from 768 px to 1200 px (see `scaleMask`, and the mapValues at the
        // measure site). Deliberately NOT re-measured the way export does it: `LocalMasks.measure`
        // and `SubjectInstances.detect` are Vision passes costing hundreds of milliseconds, which is
        // affordable once per exported file and absurd every time somebody lets go of a slider.
        // Nothing real is lost — a mask has always been an upscale of something small.
        let sourceMasks = canvasMaskBitmaps
        let renderURL = url

        // Boxed for the same reason as the candidate stage's `Inputs`: `CIImage` is `Sendable` on
        // the macOS 27 SDK and not on the one CI builds against, so capturing `fullRes`, `cached`
        // and `sourceMasks` straight into the detached task compiles here and fails there. All
        // three are read-only for the life of the task.
        struct Inputs: @unchecked Sendable {
            let fullRes: CIImage
            let cached: CIImage?
            let masks: [String: CIImage]
        }
        let inputs = Inputs(fullRes: fullRes, cached: cached, masks: sourceMasks)

        Task.detached(priority: .utility) { [weak self] in
            // Build the display image if this is the first fine render for this photograph. For
            // anything that is not RAW, ImageIO decodes straight to the size we want; RAW goes
            // through the decode already in hand rather than reading the file twice.
            //
            // The RAW path is a real decode, so it queues on the decode lane like every other one;
            // the render that follows is on the render lane. Neither occupies this task's thread.
            let display: CIImage = await Offload.run(.decode, qos: .utility) { () -> ImageBox in
                if let cached = inputs.cached { return ImageBox(image: cached) }
                if let fast = PerceptionProxy.fromFile(url, maxEdge: target,
                                                       matching: inputs.fullRes.extent) {
                    return ImageBox(image: Self.materialiseDecoded(fast))
                }
                return ImageBox(image: Self.materialiseDecoded(
                    PerceptionProxy.downsample(inputs.fullRes, maxEdge: target)))
            }.image
            let displayBox = ImageBox(image: display)
            guard let cg = await Offload.run(.render, qos: .utility, { () -> CGImage? in
                let extent = displayBox.image.extent
                let bitmaps = inputs.masks.mapValues { Self.scaleMask($0, to: extent) }
                let rendered = Renderer.render(displayBox.image, with: recipe, maskBitmaps: bitmaps)
                return Self.sharedContext.createCGImage(rendered, from: rendered.extent)
            }) else {
                return
            }
            // Handed to a main-actor METHOD as one boxed value, rather than published from inside
            // `MainActor.run`.
            //
            // Two separate CI-only failures are being avoided here. `MainActor.run { guard let
            // self … }` reads naturally and does not compile there: `self` is task-isolated out
            // here, so capturing it in a main-actor closure is "sending 'self' risks causing data
            // races" — the compiler cannot see that every use inside is a main-actor one. Calling an
            // isolated method with `await` never sends `self` anywhere; it stays on its own actor.
            //
            // And the payload has to cross as a single `Sendable` box rather than as `CIImage` and
            // `CGImage` parameters, which would just move the same complaint from `self` to the
            // arguments. Sound for the same reason as `Inputs`: nothing here touches `finished`
            // again after the hop.
            await self?.adoptFineRender(FineRender(display: display, cg: cg,
                                                   url: renderURL, token: token))
        }
    }

    /// A finished fine render, boxed so it can cross from the render task to the main actor in one
    /// piece. `@unchecked` for the SDK reason recorded at the call site, and sound because the
    /// render task hands this over and never looks at it again.
    private struct FineRender: @unchecked Sendable {
        let display: CIImage
        let cg: CGImage
        let url: URL
        let token: Int
    }

    /// Publish a finished fine render, if it is still the one being waited for.
    ///
    /// Split out of `fineRender` so the hop back is a call to a main-actor method rather than a
    /// `MainActor.run` closure that captures `self` — see the note at the call site. The staleness
    /// checks live here, on the actor that owns the state they read, which is where they belong.
    @MainActor
    private func adoptFineRender(_ finished: FineRender) {
        guard fineToken == finished.token, loadedURL == finished.url else { return }
        displayCI = finished.display
        displayCIURL = finished.url
        // ONLY `active`, never `lastRenderedCI`. That one feeds the histogram and the craft
        // self-check, both of which are read off the 1200 px render — publishing a different
        // resolution into it would change measured numbers as a side effect of the picture
        // getting sharper, which is precisely the class of bug the note on `measureOn`
        // exists to warn about.
        preview.active = TaggedPreview(url: finished.url,
                                       image: NSImage(cgImage: finished.cg, size: .zero))
    }

    /// The objective craft self-check (clipping / skin / cast) runs ~200 ms after the last edit, so
    /// dragging a slider stays smooth and the flags settle once you stop.
    private func scheduleCraftCheck() {
        craftToken += 1
        let token = craftToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.craftToken == token, let r = self.preview.lastRenderedCI else { return }
            // OFF THE MAIN THREAD. Measured on a rendered proxy: `ImageStatistics.compute` 1.2 ms
            // and `FaceSkin.read` — which runs Vision — 10.2 ms, both of which used to run right
            // here, on the thread drawing the window, 200 ms after every edit. The debounce made it
            // rare rather than absent, and "rare" is what a stutter is.
            let measured = MeasuredFrame(image: r, condition: self.perception?.lighting.condition)
            Task.detached(priority: .userInitiated) {
                // On the vision lane — a render and a Vision request — not on this pool thread.
                let reading = await Offload.run(.vision) { () -> CraftFix.Reading? in
                    guard let stats = try? ImageStatistics.compute(measured.image) else { return nil }
                    return CraftFix.Reading(stats: stats,
                                            face: FaceSkin.read(in: measured.image),
                                            condition: measured.condition)
                }
                guard let reading else {
                    await MainActor.run {
                        guard self.craftToken == token else { return }
                        self.lastCraftReading = nil; self.activeCraftIssues = []
                    }
                    return
                }
                let issues = reading.issues
                await MainActor.run {
                    // The token is checked AGAIN on the way back: an edit made while this was
                    // measuring means these flags describe a frame that is no longer on screen.
                    guard self.craftToken == token else { return }
                    self.lastCraftReading = reading
                    self.activeCraftIssues = issues
                }
            }
        }
    }

    func recordCurrentPick() {
        guard let selectedId = selectedCandidateId,
              let candidate = candidates.first(where: { $0.id == selectedId }) else { return }
        // Log the manual adjustments as the DIFF from the candidate Kelvin generated.
        let edits = manualTweaks()
        var pick = PreferencePick(
            imageId: imageId,
            perceptionHash: candidate.baseRecipe.provenance?.perceptionHash,
            shown: candidates.map { $0.id },
            chosen: selectedId,
            subsequentManualEdits: edits.isEmpty ? nil : edits)
        // WAITS FOR THE HASH, unlike the saved edit above. A pick is the training signal this whole
        // app is built around (CLAUDE.md, the one-sentence differentiator), and a pick recorded
        // against a blank image id is a pick that can never be joined back to a photograph. Better
        // to log it a second late than to log it useless.
        Task { [weak self] in
            guard let self else { return }
            pick.imageId = await self.resolvedImageId() ?? ""
            try? await self.store.record(pick: pick)
        }
    }

    /// The name a photographer gave a subject mask, or the name Vision gave it — never a raw id.
    private func label(forInstanceId id: String) -> String {
        userMasks.first { $0.instanceId == id }?.name
            ?? userMasks.first { $0.instanceId == id }?.instanceLabel
            ?? subjectInstances.first { $0.id == id }?.label
            ?? userMasks.first { $0.id.uuidString == id }?.displayName   // a tapped object (D32)
            ?? "a subject mask"
    }

    func exportFullResolution(to exportURL: URL) async {
        // NOT a bare `return`. The workspace and the Export button appear as soon as the proxy
        // decodes, but `activeRecipe` is nil until the candidates land — so clicking Export in that
        // window, naming a file and pressing Save produced no file, no error and no message at all.
        // The user is left believing they exported something.
        guard let fullRes = fullResCI, let recipe = activeRecipe else {
            statusMessage = "Still preparing this photo — try the export again in a moment"
            return
        }
        // Refuse a destination that is one of the source photographs. Batch export refuses this
        // inside `Destination.prepare`; the single-photo path has only the save panel's generic
        // "Replace?" prompt, which is no defence against writing over the original being edited.
        let target = exportURL.standardizedFileURL.resolvingSymlinksInPath()
        let sources = folderPhotos + (imageURL.map { [$0] } ?? [])
        if sources.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == target }) {
            statusMessage = "That would overwrite an original — choose a different name or folder"
            return
        }
        isProcessing = true
        statusMessage = "Rendering full resolution…"
        // OFF THE MAIN ACTOR. `AppState` is `@MainActor`, and `async` does NOT move work off an
        // actor — an async method on a main-actor type runs on the main thread until it awaits
        // something that hops. So this ran a full-resolution render, an `ImageWriter.write`, and —
        // via `fullResolutionMaskBitmaps` — TWO 60-megapixel Vision passes, all on the thread
        // drawing the window. The app was frozen for the entire export, including the
        // "Rendering full resolution…" message, which could not paint.
        //
        // This is the third instance of a failure mode this codebase has documented twice
        // already: thumbnails decoding whole RAWs during view layout, and decode on the MainActor.
        // The pattern is always the same and always looks like correct code.
        //
        // Same navigation race as the share path: the render takes seconds, the filmstrip stays
        // live, and the pick log reads live state — so record only if this is still the same
        // photograph when the render lands.
        let renderedURL = imageURL
        let result = await renderCurrentPhoto(fullRes, recipe: recipe, to: exportURL,
                                              metadata: exportMetadata)

        switch result {
        case .success(let lost):
            if lost.isEmpty {
                statusMessage = "Exported \(exportURL.lastPathComponent)"
            } else {
                // Named, not counted. "One mask is missing" sends someone hunting; "Person 2" tells
                // them what to check.
                let names = lost.map { label(forInstanceId: $0) }.joined(separator: ", ")
                statusMessage = "Exported \(exportURL.lastPathComponent) — but \(names) "
                    + "couldn't be found again at full size, so that edit is not in the file"
            }
            // Exporting is the one unambiguous signal of preference, so it's logged. NOTE: nothing
            // currently reads this back — candidates are generated fresh per photo, by design (the
            // way to reuse an edit is Batch apply, not a cross-image average). The log exists so
            // that decision can be revisited with real data; it is not a live learning loop, and
            // the UI must not claim otherwise.
            if imageURL == renderedURL { recordCurrentPick() }
        case .failure(let error):
            statusMessage = "Export failed — \(error.localizedDescription)"
        }
        // Only if the photograph has not changed underneath: otherwise the flag now belongs to the
        // next photo's load, which clears it itself.
        if imageURL == renderedURL { isProcessing = false }
    }

    /// The single-photo render-and-write path — ONE of it, shared by Export and Share, because a
    /// second copy is how the file someone texts stops matching the file they would have saved.
    /// Honours every export setting except the metadata policy, which each caller decides.
    ///
    /// The success value carries WHICH subject masks could not be found again at full resolution,
    /// because the renderer's response to a missing bitmap is to skip that mask silently. A
    /// per-subject local edit could therefore be absent from the written file while the status
    /// line said "Exported IMG_1234.jpg". The code that was supposed to report this existed
    /// and was never called from anywhere — dead since it was, and since deleted —
    /// written, while the live path inlined the re-identification and discarded `unmatched`.
    private func renderCurrentPhoto(_ fullRes: CIImage, recipe: Recipe, to url: URL,
                                    metadata: ImageWriter.MetadataPolicy) async
        -> Result<[String], Error> {
        // The bitmaps are computed on the detached side, because that is where the Vision
        // passes are, and they are the expensive part. See `exportFullResolution` for why none
        // of this may run on the main actor.
        let masksNeeded = recipe.masks?.isEmpty == false
        let references = subjectInstances.filter { inst in
            userMasks.contains { $0.boundInstanceId == inst.id }
        }.map(\.reference)
        let input = ExportInput(fullRes: fullRes, recipe: recipe, url: url,
                                metadata: metadata, format: exportFormat,
                                size: exportSize, colorSpace: exportColorSpace,
                                hdrSource: exportHDR && exportFormatId == "heic" ? loadedURL : nil)
        // Two lanes: the Vision passes on theirs, the write on the export lane. Neither is on a
        // cooperative thread while it works — see `Offload`.
        let matteSource = loadedURL
        let measured = await Offload.run(.vision) { () -> ExportMasks in
            guard masksNeeded else { return ExportMasks(bitmaps: [:], lost: []) }
            let delivery = LocalMasks.measureForDelivery(in: input.fullRes, reidentifying: references,
                                                         segmenting: input.recipe.masks ?? [],
                                                         mattes: matteSource.flatMap(CameraMattes.read(from:)))
            return ExportMasks(bitmaps: delivery.bitmaps, lost: delivery.unmatched)
        }
        do {
            try await Offload.run(.export) {
                let rendered = Renderer.render(input.fullRes, with: input.recipe, maskBitmaps: measured.bitmaps)
                try ImageWriter.write(
                    rendered,
                    to: input.url, format: input.format, metadata: input.metadata,
                    size: input.size, colorSpace: input.colorSpace,
                    hdr: input.hdrSource.flatMap { HDRDelivery.companion(forEdit: rendered, from: $0) })
            }
            return .success(measured.lost)
        } catch { return .failure(error) }
    }

    /// The mask stack an export measured, and the subjects it could not find again. Boxed for the
    /// lane crossing, on the same promise as every other box in this file.
    private struct ExportMasks: @unchecked Sendable {
        let bitmaps: [String: CIImage]
        let lost: [String]
    }

    /// Render the current photograph for the share sheet and hand back the file, or nil with the
    /// reason already on the status line. The same render `exportFullResolution` does — recipe,
    /// masks, format, size — differing only in destination and in what metadata rides along.
    ///
    /// The file goes in a FRESH directory under the app's own temp, never beside anyone's
    /// originals (the promise in CLAUDE.md §3), and never over the previous share — Messages or
    /// AirDrop may still be copying that one when the next share starts. The system clears temp;
    /// nothing here needs to outlive it, because the render is reproducible from the edit.
    func renderCurrentPhotoForSharing() async -> URL? {
        // The button disables on `isPreparingShare`, but a keyboard-queued second press can land
        // before SwiftUI repaints — this guard is what actually prevents two concurrent renders.
        guard !isPreparingShare else { return nil }
        // Same trap as Export: the workspace appears before the candidates land, and a share
        // that silently produces nothing reads as a broken button.
        guard let fullRes = fullResCI, let recipe = activeRecipe else {
            statusMessage = "Still preparing this photo — try sharing again in a moment"
            return nil
        }
        isPreparingShare = true
        defer { isPreparingShare = false }
        statusMessage = "Rendering to share…"
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(Branding.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        // The export filename, not a generic one: the file's name is what Messages shows and
        // what lands in someone's Downloads, and "kelvin-edit 3" tells them nothing.
        let out = dir.appendingPathComponent(suggestedExportName(ext: exportFormat.fileExtension))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            statusMessage = "Couldn't make a file to share — \(error.localizedDescription)"
            return nil
        }
        // OPPOSITE default to Export. An export is a deliberate delivery with a panel in the
        // way; a share is three clicks into a message thread, so the position stays out unless
        // this photograph's toggle was set — AND this photograph verifiably has a position. The
        // second half matters: the flag can be true while the checkbox is hidden (set, then the
        // capture info was still loading), and a hidden control must never be the thing deciding
        // what leaves the machine. No location, no `asShot` by accident.
        let metadata: ImageWriter.MetadataPolicy =
            (shareIncludeLocation && capture.location != nil) ? .asShot : .withoutLocation
        // The photograph this render belongs to. The render takes seconds and nothing freezes
        // the filmstrip — nor should it — so by completion the user may be looking at another
        // frame entirely. The FILE is safe (everything above was captured before the await); the
        // pick log is not, and a "chosen" record for a photo the user never picked is exactly
        // the fake signal the preference store must not learn from.
        let renderedURL = imageURL
        switch await renderCurrentPhoto(fullRes, recipe: recipe, to: out, metadata: metadata) {
        case .success(let lost):
            if lost.isEmpty {
                statusMessage = "Sharing \(out.lastPathComponent)"
            } else {
                let names = lost.map { label(forInstanceId: $0) }.joined(separator: ", ")
                statusMessage = "Sharing \(out.lastPathComponent) — but \(names) "
                    + "couldn't be found again at full size, so that edit is not in the file"
            }
            // A share is an export by another door — but the pick is logged only when a service
            // is actually CHOSEN (see `SharePresenter.onDidChoose`), and only if this is still
            // the same photograph; the URL here is what the chooser callback checks against.
            pendingSharePickURL = renderedURL
            return out
        case .failure(let error):
            statusMessage = "Couldn't render for sharing — \(error.localizedDescription)"
            return nil
        }
    }

    /// Render every photograph in this shoot that carries a saved edit, each with ITS OWN recipe.
    ///
    /// The hole this fills: `exportFullResolution` handles one photo, and Batch apply propagates ONE
    /// look across a folder by re-perceiving every frame. Neither renders the twenty frames somebody
    /// actually sat down and edited — which was the last step of a shoot, and had no button.
    ///
    /// Masks are re-measured per photograph, exactly as batch does: a subject mask is measured on
    /// the proxy and must be re-found at full resolution, and the frames differ.
    /// The running batch export, so it can be stopped. One at a time; the button that starts
    /// one is replaced by the one that stops it while it runs.
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    /// True for the life of a batch export. The footer swaps Export for Stop on it.
    private(set) var isExporting = false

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

    /// Mask bitmaps crossing a lane boundary. Same promise as `ImageBox`.
    private struct MaskBox: @unchecked Sendable { let bitmaps: [String: CIImage] }

    /// Everything a detached export needs, boxed so it can cross the actor boundary. `CIImage` and
    /// `Recipe` are safe to read from another thread here — the box exists to say so explicitly
    /// rather than to launder a race.
    private struct ExportInput: @unchecked Sendable {
        let fullRes: CIImage
        let recipe: Recipe
        let url: URL
        let metadata: ImageWriter.MetadataPolicy
        let format: ImageWriter.Format
        let size: ImageWriter.Size
        let colorSpace: ImageWriter.ColorSpace
        /// The photograph the render came from, when HDR highlights are wanted (D28): its RAW
        /// headroom becomes the HEIC's gain map. Nil for an SDR export.
        let hdrSource: URL?
    }


    /// The manual edits as a DIFF from the candidate Kelvin generated — carried onto every batch
    /// photo (as offsets, so each frame keeps its own adapted baseline) and logged as the pick's
    /// subsequent edits. Only meaningfully-changed fields are included.
    private func manualTweaks() -> [String: Double] {
        var t: [String: Double] = [:]
        func d(_ key: String, _ a: Double, _ b: Double, _ eps: Double) { if abs(a - b) > eps { t[key] = a - b } }
        d("exposure_ev", edit.exposureEV, editBaseline.exposureEV, 0.01)
        d("contrast", edit.contrast, editBaseline.contrast, 0.5)
        d("highlights", edit.highlights, editBaseline.highlights, 0.5)
        d("shadows", edit.shadows, editBaseline.shadows, 0.5)
        d("whites", edit.whites, editBaseline.whites, 0.5)
        d("blacks", edit.blacks, editBaseline.blacks, 0.5)
        d("vibrance", edit.vibrance, editBaseline.vibrance, 0.5)
        d("saturation", edit.saturation, editBaseline.saturation, 0.5)
        d("clarity", edit.clarity, editBaseline.clarity, 0.5)
        d("texture", edit.texture, editBaseline.texture, 0.5)
        d("dehaze", edit.dehaze, editBaseline.dehaze, 0.5)
        d("fusion", edit.fusion, editBaseline.fusion, 0.5)
        d("tint", edit.tint, editBaseline.tint, 0.5)
        if let et = edit.temperatureK, let bt = editBaseline.temperatureK, abs(et - bt) > 5 {
            t["temperatureK"] = et - bt
        }
        return t
    }

    /// Pure: reads only its arguments, so a batch worker can call it off the actor.
    nonisolated static func applyTweaks(_ t: [String: Double], to g: inout GlobalAdjustments) {
        g.exposureEV = Self.clampStep(g.exposureEV + (t["exposure_ev"] ?? 0), -5...5, 0.05)
        g.contrast = Self.clampStep(g.contrast + (t["contrast"] ?? 0), -100...100, 1)
        g.highlights = Self.clampStep(g.highlights + (t["highlights"] ?? 0), -100...100, 1)
        g.shadows = Self.clampStep(g.shadows + (t["shadows"] ?? 0), -100...100, 1)
        g.whites = Self.clampStep(g.whites + (t["whites"] ?? 0), -100...100, 1)
        g.blacks = Self.clampStep(g.blacks + (t["blacks"] ?? 0), -100...100, 1)
        g.vibrance = Self.clampStep(g.vibrance + (t["vibrance"] ?? 0), -100...100, 1)
        g.saturation = Self.clampStep(g.saturation + (t["saturation"] ?? 0), -100...100, 1)
        g.clarity = Self.clampStep(g.clarity + (t["clarity"] ?? 0), -100...100, 1)
        g.texture = Self.clampStep(g.texture + (t["texture"] ?? 0), -100...100, 1)
        g.dehaze = Self.clampStep(g.dehaze + (t["dehaze"] ?? 0), 0...100, 1)
        g.fusion = Self.clampStep(g.fusion + (t["fusion"] ?? 0), 0...100, 1)
        g.tint = Self.clampStep(g.tint + (t["tint"] ?? 0), -100...100, 1)
        // As-shot is 6500 — the renderer's no-op — not 5500. Against 5500 a tweak of +200 K landed
        // 800 K warmer than the frame it was measured on.
        if let dt = t["temperatureK"] { g.temperatureK = (g.temperatureK ?? 6500) + dt }
    }

    /// The ids of the auto-masks on the current candidate (e.g. "subject", "sky"), for the UI.
    var baseMaskIds: [String] { baseMasks.map { $0.id } }

    /// Whether a SUBJECT was segmented in this photo — not necessarily a person.
    ///
    /// The name is kept because it is what every call site reads, but the doc used to say "a person"
    /// and that was the mislabel behind a reported halo: `SubjectMask.subject` falls back to Vision's
    /// generic salient-instance segmentation, which on a landscape returns the landscape. Subject and
    /// Background masks are legitimate on any subject — a dog, a bird, a sea stack — so this stays
    /// the gate for those. Anything that genuinely needs a *person* asks `subjectIsPerson`.
    var hasPerson: Bool { proxyMaskBitmaps["subject"] != nil }

    /// Whether the subject mask came from person segmentation rather than the salient-object
    /// fallback. The difference is invisible in the mask and decisive in the copy: a card that says
    /// "the detected person" over a mask of a rock is how somebody ends up lifting a rock.
    var subjectIsPerson: Bool { localMeasure.subjectOrigin == .person }
    var hasSky: Bool { proxyMaskBitmaps["sky"] != nil }

    /// A binding for the white-balance slider (absolute Kelvin; nil → as-shot, which is 6500).
    ///
    /// 6500 and not 5500, because 6500 is what the renderer's no-op is and lower Kelvin renders
    /// WARMER: reporting as-shot as 5500 drew the thumb 1000 K to the warm side of the picture
    /// actually on screen, showed the control as modified when nothing had been applied, and made
    /// the smallest possible drag jump the photograph a thousand Kelvin. The same sentinel had
    /// already been found and fixed once in the engine (see `RecipeEngine`'s note); this was the
    /// copy in the slider.
    var temperatureBinding: Binding<Double> {
        Binding(get: { self.edit.temperatureK ?? 6500 },
                set: { self.edit.temperatureK = $0; self.updateActiveRecipe() })
    }

    // Active look's white balance for the rail (nil = as-shot).
    /// Straight from `edit` rather than from `activeRecipe`, which no longer publishes. Identical
    /// by construction: `updateActiveRecipe` assigns `finalRecipe.global = edit`.
    var activeTemperature: Double? { edit.temperatureK }

    /// Pure, so the batch worker can clamp off the actor too.
    nonisolated static func clampStep(_ v: Double, _ r: ClosedRange<Double>, _ step: Double) -> Double {
        let c = min(r.upperBound, max(r.lowerBound, v))
        return (c / step).rounded() * step
    }

    /// Results of the off-main candidate build. CIContext/CGImage are thread-safe; NSImage built
    /// from a CGImage is immutable here, so carrying them across is sound.
    /// The candidate stage's result crossing back from the render lane.
    private struct CanvasComposition: @unchecked Sendable {
        let composition: ShippedCandidates.Composition
        let previews: [String: CGImage]
    }

    /// Everything the decode stage produces. Bundled so the whole of it can be computed on a
    /// background thread and handed back in one hop — decoding a 60 MP RAW, materialising the
    /// proxy and hashing the file are all far too slow to sit on the main thread.
    private struct DecodedPhoto: @unchecked Sendable {
        let fullRes: CIImage
        let perceptionProxy: CIImage
        let proxy: CIImage
        let originalPreview: NSImage?
    }

    /// What measuring the proxy yields: histogram statistics, the local mask stack, and the focus
    /// reading. Vision segmentation and the statistics pass are both heavy enough to freeze the UI.
    private struct MeasuredPhoto: @unchecked Sendable {
        let stats: ImageStatistics
        let masks: LocalMasks.Measured
        let focus: FocusMeasure.Reading
        /// Each separable subject in the frame, for the mask list.
        let instances: [SubjectInstances.Instance]
        /// The ENGINE's focus reading — nil unless `KELVIN_CLARITY_FOCUS` is on. Distinct from
        /// `focus` above, which is the strip's triage reading off the 1200 px edit proxy: this one
        /// is taken on the 768 px perception proxy, the image the statistics come from, because a
        /// reading that feeds a recipe must be measured where every other recipe input is — the
        /// canvas and the export resolving one photograph two ways is the bug that rule exists for.
        let engineFocus: FocusMeasure.Reading?
    }

    /// The photograph most recently asked for, readable from any lane without the main actor.
    ///
    /// STALE WORK IS DROPPED AT THE LANE DOOR. Arrowing through a shoot asks for a decode per key
    /// press, and the one that matters is the last. Every stage after the decode already checks
    /// `imageURL == url` and bails, but a job that has reached the head of a serial lane has
    /// already been paid for — measured at a second per RAW decode, so a burst of ten presses put
    /// the frame you stopped on nine seconds behind frames you had left. A lane job looks here
    /// first and declines if the request has moved on.
    nonisolated private static let latestRequest = LatestRequest()

    /// The app's own account of a photograph's life: opened, decoded, perceived, candidates — with
    /// times. `log show --predicate 'subsystem == "app.usekelvin.kelvin"'` used to return four
    /// hours of Apple's noise and nothing from Kelvin, which made "it did something odd" a question
    /// with no evidence. Four lines per photograph is the whole cost.
    nonisolated private static let lifecycle = Logger(subsystem: Branding.bundleIdentifier, category: "Lifecycle")
    private final class LatestRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL?
        func set(_ u: URL) { lock.withLock { url = u } }
        func isCurrent(_ u: URL) -> Bool { lock.withLock { url == u } }
    }

    /// The measurement's two inputs, boxed to cross onto the Offload lanes. Same promise as
    /// `Inputs` in the candidate build: read-only for the whole of the measurement.
    private struct MeasureInputs: @unchecked Sendable {
        let proxy: CIImage
        let measureOn: CIImage
    }

    /// Everything the vision lane measures — `MeasuredPhoto` minus the focus reading, which is
    /// Core Image and runs on its own lane alongside.
    private struct MeasuredSansFocus: @unchecked Sendable {
        let stats: ImageStatistics
        let masks: LocalMasks.Measured
        let instances: [SubjectInstances.Instance]
        /// See `MeasuredPhoto.engineFocus`. "SansFocus" still holds: this is not the triage
        /// reading, and it is nil whenever the damping switch is off, which is the default.
        let engineFocus: FocusMeasure.Reading?
    }

    /// The decode lane's OWN Core Image context. A `CIContext` serialises its renders behind one
    /// lock, and the read-ahead decode holding that lock while parked inside RawCamera — with the
    /// foreground's renders queued behind it — is exactly the shape of the 21 August 2026 deadlock.
    /// Decodes materialise through this context; everything that renders an already-decoded image
    /// uses `sharedContext`; the two never wait on each other. Same `(unsafe)` reasoning as below.
    nonisolated(unsafe) static let decodeContext: CIContext = {
        let opts: [CIContextOption: Any] = [.cacheIntermediates: false, .highQualityDownsample: false]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: opts) }
        return CIContext(options: opts)
    }()

    /// `materialiseShared`, through the decode context. For use inside `Offload.run(.decode)` only.
    /// The two images every path edits and measures on, built ONE way: the 1200 px edit proxy
    /// (ImageIO's reduced decode for anything that is not RAW, a real decode for RAW), and the 768 px
    /// measurement proxy DERIVED from it. `loadPhoto` has always built them like this; the export,
    /// the carried-finish solve and the shoot check each built the 768 px image straight from the
    /// file instead — close (the same recipe on 78 of 79 frames, `proxy-compare`), and still two
    /// sets of pixels for one photograph. One helper, so there is one set.
    nonisolated static func proxies(for url: URL, decoded full: CIImage) -> (edit: CIImage, measure: CIImage) {
        let edit = PerceptionProxy.fromFile(url, maxEdge: 1200, matching: full.extent)
            ?? materialiseDecoded(PerceptionProxy.downsample(full, maxEdge: 1200))
        return (edit, materialiseDecoded(PerceptionProxy.downsample(edit)))
    }

    nonisolated static func materialiseDecoded(_ image: CIImage) -> CIImage {
        guard let cg = decodeContext.createCGImage(image, from: image.extent) else { return image }
        return CIImage(cgImage: cg)
    }

    /// Shared with the background candidate build — a CIContext is thread-safe and expensive to
    /// create, so one instance serves both.
    ///
    /// KEEP the `(unsafe)`. Xcode 27 reports it as unnecessary because the macOS 27 SDK marks
    /// CIContext Sendable; the SDK CI builds against does not, and there plain `nonisolated`
    /// cannot be applied to a non-Sendable constant at all. Same trap as
    /// KelvinCore/Render/ImageWriter — this site is where it was taken.
    nonisolated(unsafe) static let sharedContext: CIContext = {
        let opts: [CIContextOption: Any] = [.cacheIntermediates: true, .highQualityDownsample: false]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: opts) }
        return CIContext(options: opts)
    }()

    /// Render a lazy CIImage into a concrete bitmap-backed one, so downstream passes sample real
    /// pixels instead of re-evaluating the whole graph each time.
    private func materialise(_ image: CIImage) -> CIImage { Self.materialiseShared(image) }

    // Static twins of the two above, for use inside `Task.detached` during load. `CIContext` is
    // documented as thread-safe and `sharedContext` is already used this way by the candidate
    // build, so both stages can share the one GPU context rather than each making its own.
    nonisolated static func materialiseShared(_ image: CIImage) -> CIImage {
        guard let cg = sharedContext.createCGImage(image, from: image.extent) else { return image }
        return CIImage(cgImage: cg)
    }

    nonisolated static func ciToNSImageShared(_ ciImage: CIImage) -> NSImage? {
        guard let cg = sharedContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSZeroSize)
    }
}
