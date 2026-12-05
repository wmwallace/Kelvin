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

// MARK: - Hand-drawn gradient mask (view-model + editor)

/// A hand-added parametric mask — a radial/linear gradient or a brushed region — all plain values
/// so SwiftUI binds to it directly. Converts to the engine's `Mask` at render time.
/// A snapshot of the full manual-edit state, for undo/redo.
struct EditSnapshot: Equatable {
    var edit: GlobalAdjustments
    var userMasks: [UserMaskVM]
    var maskEnabled: [String: Bool]
    var maskStrength: [String: Double]
    var straighten: Double
    var hsl: [String: HSLAdjustment]
    /// Heals ride in the undo history like every other edit — ⌘Z after a click removes that spot.
    var healSpots: [HealSpot]
    /// The look and the automatic masks' own edits. Without them, undoing a look restored its
    /// sliders and left its curve and conversion on — a state nobody chose, and then saved — and
    /// a change to a detected mask recorded no undo step at all.
    var activeLookId: String?
    var baseMasks: [Mask]
    var maskAdjustments: [String: [String: Double]]
    var maskFeather: [String: Double]
    var maskTightness: [String: Double]
    var maskInvert: [String: Bool]
}

struct UserMaskVM: Identifiable, Equatable, Codable {
    /// `CaseIterable` so the contract tests can enumerate every kind instead of keeping their own
    /// hand-written list of them. There were three such lists — `UserMaskTests.allKinds`,
    /// `AppStateTests`' new-mask sweep, `MaskPresetTests`' capturable sweep — and a kind added
    /// without being pasted into all three is not a failing test, it is a kind that silently has no
    /// coverage. Same rule as `Mask.adjustmentKeys`: two hand-written lists cannot disagree if there
    /// is only one list.
    enum Kind: String, Codable, CaseIterable {
        case radial, linear, brush, colorRange, luminance, skin, background, subject, instance, sky
        /// The magic wand — a region grown outward from one clicked point. The contiguous
        /// counterpart to `colorRange`: that takes every matching pixel in the frame, this takes
        /// the one connected thing you pointed at.
        case wand
        /// An object picked by tapping it — Apple's segmentation, not a colour fill (D32). The wand's
        /// object-aware sibling: where the wand runs along anything the same colour as the click,
        /// this stops at the edge of the thing. Needs macOS 27.
        case object
    }
    var id = UUID()
    var kind: Kind
    var cx = 0.5, cy = 0.5, radius = 0.35, angle = 0.0, softness = 0.35
    var stamps: [BrushStamp] = []                       // brush only
    var selCenter = 0.0, selRange = 0.1, selSoftness = 0.1   // colour / luminance / skin selection
    /// Wand only: how far the fill may spread from the seed, and how softly it stops. The seed
    /// itself is `cx`/`cy` — it is a point on the picture, which is exactly what those already mean
    /// for a radial mask, and inventing a second pair of coordinates for the same idea is how two
    /// fields that must agree end up disagreeing.
    var wandTolerance = 0.10, wandSoftness = 0.25
    /// Object only: the taps on the photograph — on the object, and ⌥-clicked off it. The whole of
    /// the mask; the pixels are made again from these wherever it is rendered.
    var objectInclude: [SegmentSeed.Point] = [], objectExclude: [SegmentSeed.Point] = []
    var objectSeed: SegmentSeed { SegmentSeed(include: objectInclude, exclude: objectExclude) }
    /// The local adjustments this mask carries. Keys and ranges live in
    /// `AppState.maskAdjustmentSpecs`, and the editor builds its sliders from that list, so a
    /// hand-drawn mask and an auto mask can never again offer different controls.
    ///
    /// It used to be exposure/contrast/saturation and nothing else, while the renderer honoured
    /// six — so `shadows`, `highlights` and `vibrance` were unreachable on every mask a user
    /// drew: radial, graduated, brush, colour, luminance, skin, background, subject, instance.
    /// All nine. The two auto masks got the full set. The sharpest version of the gap is that
    /// `RecipeEngine.subjectMask` reaches for `shadows` deliberately — "detail recovery weighted
    /// over raw exposure, kinder to skin at any tone" — and someone painting a mask over that
    /// same face could not.
    ///
    /// Optional-with-default so a sidecar written before these existed still decodes.
    var exposure = 0.0, contrast = 0.0, saturation = 0.0
    var shadows = 0.0, highlights = 0.0, vibrance = 0.0
    var tightness = 0.0
    var feather = 0.0
    var invert = false
    /// `.instance` only: which detected subject this mask is for. The renderer looks the bitmap up
    /// under this id, and the export path matches it back to a fresh full-resolution detection —
    /// see `SubjectInstances.reidentify`, because the id is a per-pass index and means nothing on
    /// its own. Optional (and absent from older sidecars) so decoding an edit saved before
    /// per-subject masks existed still works.
    var instanceId: String?
    /// The label as it was when the mask was made ("Person 2", "Cat"). Stored rather than looked
    /// up so an edit reopened after a detection that came back slightly differently still says
    /// what the photographer thought they were editing.
    var instanceLabel: String?
    /// WHERE the subject was, normalised, when the mask was made — the part of its identity that
    /// survives a sidecar. The id does not: reopen the photo and the segmentation runs again with
    /// fresh per-pass indices, so a saved mask keyed only by id comes back pointing at nobody. The
    /// box is what `rekeyInstanceMasks` matches on to find the same subject again.
    var instanceBox: CGRect?
    /// Kind at the time, for the same reason — it tie-breaks the match.
    var instanceKind: SubjectInstances.Kind?
    /// What the photographer calls this mask. Nil falls back to the kind's name, which is how it
    /// was: three radial masks were all called "Radial", in a list, with nothing to tell them
    /// apart. Fine with one mask and useless with four.
    var name: String?
    /// THE UNIVERSAL MODIFIER. Narrows whatever region this mask defines to pixels that also fall
    /// in a colour or luminance range — "the skin within this person", "the highlights inside this
    /// graduated filter", "the reds in the bottom half".
    ///
    /// `.skin` used to be the only mask that could do this, because the intersection was written
    /// into the renderer as a special case for one type. It is available on every mask now, which
    /// is the whole point of collapsing the kinds into one primitive.
    enum Refinement: String, Codable, CaseIterable { case none, colour, luminance }
    var refinement: Refinement = .none
    var refineCenter = 0.06, refineRange = 0.12, refineSoftness = 0.06

    /// The subject this mask is bound to, when it is bound to one — `.instance` always, `.skin`
    /// when scoped to a single person. Every site that re-identifies subjects (export at full
    /// resolution, re-keying after a fresh detection) must use THIS rather than testing the kind,
    /// so a new instance-bound kind cannot be silently left out of re-identification again.
    var boundInstanceId: String? {
        (kind == .instance || kind == .skin) ? instanceId : nil
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, cx, cy, radius, angle, softness, stamps, selCenter, selRange, selSoftness
        case exposure, contrast, saturation, instanceId, instanceLabel, instanceBox, instanceKind
        case tightness, feather, invert
        // EVERY STORED PROPERTY MUST BE LISTED HERE. With an explicit `CodingKeys`, the synthesised
        // encoder writes only what this enum names — so a property added above and forgotten here
        // is not a smaller file, it is silent data loss. `init(from:)` decodes these with
        // defaults, which is exactly what made it invisible: the values came back looking like
        // untouched defaults rather than like something that failed to save.
        //
        // Lost this way until now: the three adjustments hand-drawn masks had just gained
        // (shadows, highlights, vibrance), every mask's name, and the whole refine feature. All of
        // it survived switching photos, because that path keeps objects in memory, and vanished on
        // relaunch.
        case shadows, highlights, vibrance, name
        case refinement, refineCenter, refineRange, refineSoftness
        case wandTolerance, wandSoftness
        case objectInclude, objectExclude
    }

    init(id: UUID = UUID(), kind: Kind, cx: Double = 0.5, cy: Double = 0.5, radius: Double = 0.35, angle: Double = 0.0, softness: Double = 0.35, stamps: [BrushStamp] = [], selCenter: Double = 0.0, selRange: Double = 0.1, selSoftness: Double = 0.1, exposure: Double = 0.0, contrast: Double = 0.0, saturation: Double = 0.0, instanceId: String? = nil, instanceLabel: String? = nil, instanceBox: CGRect? = nil, instanceKind: SubjectInstances.Kind? = nil, tightness: Double = 0.0, feather: Double = 0.0, invert: Bool = false) {
        self.id = id; self.kind = kind; self.cx = cx; self.cy = cy; self.radius = radius; self.angle = angle; self.softness = softness
        self.stamps = stamps; self.selCenter = selCenter; self.selRange = selRange; self.selSoftness = selSoftness
        self.exposure = exposure; self.contrast = contrast; self.saturation = saturation
        self.instanceId = instanceId; self.instanceLabel = instanceLabel; self.instanceBox = instanceBox; self.instanceKind = instanceKind
        self.tightness = tightness; self.feather = feather; self.invert = invert
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decode(Kind.self, forKey: .kind)
        cx = try c.decodeIfPresent(Double.self, forKey: .cx) ?? 0.5
        cy = try c.decodeIfPresent(Double.self, forKey: .cy) ?? 0.5
        radius = try c.decodeIfPresent(Double.self, forKey: .radius) ?? 0.35
        angle = try c.decodeIfPresent(Double.self, forKey: .angle) ?? 0.0
        softness = try c.decodeIfPresent(Double.self, forKey: .softness) ?? 0.35
        stamps = try c.decodeIfPresent([BrushStamp].self, forKey: .stamps) ?? []
        selCenter = try c.decodeIfPresent(Double.self, forKey: .selCenter) ?? 0.0
        selRange = try c.decodeIfPresent(Double.self, forKey: .selRange) ?? 0.1
        selSoftness = try c.decodeIfPresent(Double.self, forKey: .selSoftness) ?? 0.1
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0.0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0.0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0.0
        instanceId = try c.decodeIfPresent(String.self, forKey: .instanceId)
        instanceLabel = try c.decodeIfPresent(String.self, forKey: .instanceLabel)
        instanceBox = try c.decodeIfPresent(CGRect.self, forKey: .instanceBox)
        instanceKind = try c.decodeIfPresent(SubjectInstances.Kind.self, forKey: .instanceKind)
        tightness = try c.decodeIfPresent(Double.self, forKey: .tightness) ?? 0.0
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0.0
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        // The decoder is HAND-WRITTEN, so adding a key to `CodingKeys` fixes encoding and leaves
        // decoding still ignoring it — the file grows the field and nothing reads it back. Both
        // halves or neither.
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0.0
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 0.0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0.0
        name = try c.decodeIfPresent(String.self, forKey: .name)
        refinement = try c.decodeIfPresent(Refinement.self, forKey: .refinement) ?? .none
        refineCenter = try c.decodeIfPresent(Double.self, forKey: .refineCenter) ?? 0.06
        refineRange = try c.decodeIfPresent(Double.self, forKey: .refineRange) ?? 0.12
        refineSoftness = try c.decodeIfPresent(Double.self, forKey: .refineSoftness) ?? 0.06
        wandTolerance = try c.decodeIfPresent(Double.self, forKey: .wandTolerance) ?? 0.10
        wandSoftness = try c.decodeIfPresent(Double.self, forKey: .wandSoftness) ?? 0.25
        objectInclude = try c.decodeIfPresent([SegmentSeed.Point].self, forKey: .objectInclude) ?? []
        objectExclude = try c.decodeIfPresent([SegmentSeed.Point].self, forKey: .objectExclude) ?? []
    }

    var label: String {
        switch kind {
        case .radial: return "Radial"; case .linear: return "Graduated"; case .brush: return "Brush"
        case .colorRange: return "Colour range"; case .luminance: return "Luminance"; case .skin: return "Skin"
        case .background: return "Background"; case .sky: return "Sky"; case .wand: return "Wand"
        case .object: return "Object"
        case .subject: return "Subject"
        case .instance: return instanceLabel ?? "Subject"
        }
    }

    /// The name shown in the panel: what it was renamed to, or what kind it is.
    var displayName: String {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? label : trimmed
    }
    var hasCanvasHandles: Bool { kind == .radial || kind == .linear }

    /// Adjustments addressed by the same key the renderer and `maskAdjustmentSpecs` use, so the
    /// editor can be built from that list rather than from a hand-written set of sliders that
    /// silently fell behind it.
    subscript(adjustment key: String) -> Double {
        get {
            switch key {
            case "exposure_ev": return exposure
            case "contrast":    return contrast
            case "saturation":  return saturation
            case "shadows":     return shadows
            case "highlights":  return highlights
            case "vibrance":    return vibrance
            default:            return 0
            }
        }
        set {
            switch key {
            case "exposure_ev": exposure = newValue
            case "contrast":    contrast = newValue
            case "saturation":  saturation = newValue
            case "shadows":     shadows = newValue
            case "highlights":  highlights = newValue
            case "vibrance":    vibrance = newValue
            default:            break
            }
        }
    }

    func toMask() -> Mask {
        var adj: [String: Double] = [:]
        if exposure != 0 { adj["exposure_ev"] = exposure }
        if contrast != 0 { adj["contrast"] = contrast }
        if saturation != 0 { adj["saturation"] = saturation }
        if shadows != 0 { adj["shadows"] = shadows }
        if highlights != 0 { adj["highlights"] = highlights }
        if vibrance != 0 { adj["vibrance"] = vibrance }
        let f = feather
        let t = tightness
        let inv = invert
        // Applied to whatever region the source below produces. `.skin` still constructs its own
        // refinement from the legacy fields, so an existing skin mask is untouched by this.
        let ref: MaskSelection? = {
            switch refinement {
            case .none: return nil
            case .colour: return MaskSelection(kind: .color, center: refineCenter,
                                               range: refineRange, softness: refineSoftness)
            case .luminance: return MaskSelection(kind: .luminance, center: refineCenter,
                                                  range: refineRange, softness: refineSoftness)
            }
        }()
        switch kind {
        case .brush:
            return Mask(id: id.uuidString, type: "brush", source: "brush", invert: inv,
                        feather: f, opacity: 1, adjustments: adj, stamps: stamps, tightness: t,
                        refine: ref)
        case .radial, .linear:
            let sk: MaskShape.Kind = kind == .radial ? .radial : .linear
            return Mask(id: id.uuidString, type: sk.rawValue, source: "gradient", invert: inv,
                        feather: f, opacity: 1, adjustments: adj,
                        shape: MaskShape(kind: sk, cx: cx, cy: cy, radius: radius, angle: angle, softness: softness), tightness: t,
                        refine: ref)
        case .colorRange, .luminance:
            let k: MaskSelection.Kind = kind == .colorRange ? .color : .luminance
            return Mask(id: id.uuidString, type: k.rawValue, source: "selection", invert: inv,
                        feather: f, opacity: 1, adjustments: adj,
                        selection: MaskSelection(kind: k, center: selCenter, range: selRange, softness: selSoftness), tightness: t,
                        refine: ref)
        case .skin:
            // NOT a kind any more — a region narrowed to skin hues. Identical pixels to the old
            // bespoke path; it is just said in the general vocabulary now.
            //
            // `ref` wins when the user has set one. The editor shows the REFINE picker on every
            // kind, and this case used to ignore it and build a colour selection from the legacy
            // skin fields regardless — so choosing "Light" on a skin mask silently gave you a
            // colour narrowing instead. Worse than a dead control: the picture changed, just not
            // in the way that was asked for.
            let skinRef = ref ?? MaskSelection(kind: .color, center: selCenter,
                                               range: selRange, softness: selSoftness)
            if let inst = instanceId {
                // ONE person's skin: that subject's region, narrowed the same way. The mask's id
                // IS the instance id — the same contract as `.instance`, which is how the
                // renderer finds the bitmap and how export re-identifies the person at full
                // resolution. On a frame with three people, brightening the bride's skin must
                // not also brighten the groom's.
                return Mask(id: inst, type: "instance", source: "segmentation", invert: inv,
                            feather: f != 0 ? f : 30, opacity: 1, adjustments: adj, tightness: t,
                            refine: skinRef)
            }
            return Mask(id: id.uuidString, type: "subject", source: "segmentation", invert: inv,
                        feather: f, opacity: 1, adjustments: adj, tightness: t, refine: skinRef)
        case .background:
            // Also not a kind: the subject region, inverted. `invert` was always the modifier
            // doing the work — this case existed only to set it for you.
            let finalInvert = inv ? false : true
            let finalFeather = f != 0 ? f : 20
            return Mask(id: id.uuidString, type: "subject", source: "segmentation", invert: finalInvert,
                        feather: finalFeather, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref)
        case .subject:
            let finalFeather = f != 0 ? f : 30
            return Mask(id: id.uuidString, type: "subject", source: "segmentation", invert: inv,
                        feather: finalFeather, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref)
        case .instance:
            let finalFeather = f != 0 ? f : 30
            return Mask(id: instanceId ?? id.uuidString, type: "instance", source: "segmentation",
                        invert: inv, feather: finalFeather, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref)
        case .sky:
            // The renderer already speaks "sky" — the engine's own sky treatment uses the same
            // segmentation bitmap under the same type key. This kind just puts that region in the
            // photographer's hands, which is what makes a "Stormy sky" preset a plain mask.
            return Mask(id: id.uuidString, type: "sky", source: "segmentation", invert: inv,
                        feather: f != 0 ? f : 20, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref)
        case .wand:
            // A SEED, and the renderer regrows the pixels at whatever size it is working at. The
            // click lives in `cx`/`cy`, the same fields a radial mask uses for the same idea.
            //
            // A modest default feather: the fill already ramps its own edge across the tolerance,
            // so this is the ordinary mask softening on top of it rather than the fix for a hard
            // boundary. Too much here and a wand traced tightly round a rock reads as a glow.
            return Mask(id: id.uuidString, type: "wand", source: "region-grow", invert: inv,
                        feather: f != 0 ? f : 8, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref,
                        region: RegionSeed(x: cx, y: cy,
                                           tolerance: wandTolerance, softness: wandSoftness))
        case .object:
            // THE TAPS, never the pixels (D32): the canvas segments them on its proxy and the export
            // segments them again on its own measurement image, so the file matches the screen.
            //
            // A light default feather — Vision's matte already falls off at the edge, and a wide one
            // would put a glow round a rock the selection traced exactly.
            return Mask(id: id.uuidString, type: "object", source: "tap-segment", invert: inv,
                        feather: f != 0 ? f : 4, opacity: 1, adjustments: adj, tightness: t,
                        refine: ref, segment: objectSeed)
        }
    }
}
