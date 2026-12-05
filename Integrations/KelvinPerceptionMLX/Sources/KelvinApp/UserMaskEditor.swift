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

struct UserMaskEditor: View {
    @Binding var mask: UserMaskVM
    let onChange: () -> Void
    let onDelete: () -> Void
    var isSelected = false
    var onSelect: () -> Void = {}
    /// Select-or-deselect, for the eye in the header. Separate from `onSelect` on purpose: the card
    /// tap must only ever select, so that clicking around inside a card cannot put its selection
    /// down by accident.
    var onToggleSelected: () -> Void = {}
    var isPainting = false
    var togglePaint: () -> Void = {}
    var clearStrokes: () -> Void = {}
    var brushRadius: Binding<Double> = .constant(0.09)
    /// Whether the brush takes coverage away rather than adding it. Bound rather than a flag on the
    /// mask: it is a mode on the tool, and it persists across strokes because erasing a spill off a
    /// mask takes several passes.
    var brushMode: Binding<Bool> = .constant(false)
    /// The wand's equivalent of `isPainting`/`togglePaint`: whether the canvas is waiting for this
    /// mask's seed click. A mode rather than an always-live click, for the same reason the subject
    /// pick is one — the canvas is also how you pan and zoom.
    var isSeeding = false
    var toggleSeeding: () -> Void = {}
    /// The object tool's equivalents: the canvas is taking this mask's taps, and the taps can be
    /// thrown away. `objectStatus` is what Apple's model is doing, in words — nil when nothing.
    var isTapping = false
    var toggleTapping: () -> Void = {}
    var clearTaps: () -> Void = {}
    var objectStatus: String?
    var hasPerson = true
    /// Whether that subject is actually a person. Drives the copy on the Subject and Skin cards,
    /// which otherwise promise a person over a mask that may be a dog or a sea stack.
    var subjectIsPerson = true
    /// The detected sky, for the same class of warning as `hasPerson`: a sky mask on a frame
    /// with no sky found is quietly inert, and quiet inertness is this session's most-reported
    /// bug shape.
    var hasSky = true
    /// The detected people on this frame, for the skin mask's "whose skin" choice. Empty means
    /// no choice to offer.
    var people: [SubjectInstances.Instance] = []
    /// Save these settings as a preset — wired by the owner of the mask list.
    var onSavePreset: () -> Void = {}
    /// Bracket a tone drag so the overlay steps aside while the photograph is being judged —
    /// otherwise you are grading 60% red and the slider appears to do nothing useful.
    var onAdjustBegin: () -> Void = {}
    var onAdjustEnd: () -> Void = {}
    var canMoveUp = false
    var canMoveDown = false
    var onMoveUp: () -> Void = {}
    var onMoveDown: () -> Void = {}

    /// Skin and Background are built from the person segmentation — flag it when there isn't one,
    /// so the mask isn't just quietly inert.
    private var needsPersonButHasNone: Bool {
        (mask.kind == .skin || mask.kind == .background || mask.kind == .subject) && !hasPerson
    }

    private var needsSkyButHasNone: Bool { mask.kind == .sky && !hasSky }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(mask.label, text: Binding(
                    get: { mask.name ?? "" },
                    set: { mask.name = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12, .semibold)).foregroundColor(Theme.ink)
                    .onSubmit(onChange)
                    .help("Rename this mask")
                if isSelected && mask.kind != .brush {
                    Text("editing on canvas").font(Theme.mono(9)).foregroundColor(Theme.glow)
                }
                Spacer()
                // The off switch, next to the trash rather than instead of it. Same glyph, same
                // help text and same behaviour as the auto masks' eye: click to show where this
                // mask falls, click again to put it away. Tapping the card selects but never
                // deselects — a click that lands on the card's padding should not silently undo
                // your selection — so the deliberate "put it down" gesture needs its own button,
                // and it needs to be the thing you find when you are reaching for the trash.
                Button(action: onToggleSelected) {
                    Image(systemName: isSelected ? "eye.fill" : "eye")
                        .font(.system(size: 11))
                        .foregroundColor(isSelected ? Theme.glow : Theme.inkFaint)
                }
                .buttonStyle(.plain)
                .help(isSelected ? "Stop showing this mask on the photo (keeps its edits)"
                                 : "Show where this mask falls")
                // Which mask sits on top of which. Composites in array order, so this changes the
                // picture, not just the list.
                Button(action: onMoveUp) {
                    Image(systemName: "chevron.up").font(.system(size: 9, weight: .bold))
                        .foregroundColor(canMoveUp ? Theme.inkDim : Theme.inkFaint.opacity(0.4))
                }
                .buttonStyle(.plain).disabled(!canMoveUp)
                .help("Move this mask up the stack")
                    .accessibilityLabel("Move mask up")
                Button(action: onMoveDown) {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                        .foregroundColor(canMoveDown ? Theme.inkDim : Theme.inkFaint.opacity(0.4))
                }
                .buttonStyle(.plain).disabled(!canMoveDown)
                .help("Move this mask down the stack")
                    .accessibilityLabel("Move mask down")
                // Keep this tuning: the mask's settings become a named preset in the add menu.
                // Absent on brush and per-person masks — strokes and people belong to one
                // photograph, and a preset that silently dropped them would be a lie.
                if MaskPreset.isCapturable(mask.kind) {
                    Button(action: onSavePreset) {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 11)).foregroundColor(Theme.inkDim)
                    }
                    .buttonStyle(.plain)
                    .help("Save these settings as a preset")
                    .accessibilityLabel("Save as preset")
                }
                Button(action: onDelete) {
                    Image(systemName: "trash").font(.system(size: 11)).foregroundColor(Theme.inkDim)
                }.buttonStyle(.plain)
                .help("Delete this mask")
                .accessibilityLabel("Delete mask")
            }

            if needsPersonButHasNone || needsSkyButHasNone {
                // Same glyph and colour as the craft flags under the preview — one visual language
                // for "look at this", wherever it turns up.
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 9)).foregroundColor(Theme.warn)
                    Text(needsSkyButHasNone
                         ? "No sky detected in this photo — this mask has nothing to act on."
                         : "No person detected in this photo — this mask has nothing to act on.")
                        .font(Theme.mono(9)).foregroundColor(Theme.inkDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            switch mask.kind {
            case .brush:
                HStack(spacing: 8) {
                    Button(action: togglePaint) {
                        Text(isPainting ? "Painting…" : "Paint")
                            .font(Theme.ui(11, .semibold)).foregroundColor(isPainting ? Theme.base : Theme.ink)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(isPainting ? Theme.glow : Theme.surface2)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1)))
                    }.buttonStyle(.plain)
                    Button(action: clearStrokes) {
                        Text("Clear").font(Theme.ui(11, .semibold)).foregroundColor(Theme.inkDim)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.surface2)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1)))
                    }.buttonStyle(.plain)
                }
                // ADD / ERASE. Until `BrushStamp.erase` existed a mask could only grow, so a mask
                // that grabbed too much had to be deleted and redrawn. This is also the hand
                // correction for a wand that leaked: paint on the rock, switch to Erase, take the
                // spill back off the sky.
                Picker("", selection: brushMode) {
                    Text("Add").tag(false)
                    Text("Erase").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                ToneSlider(label: "Brush size", value: brushRadius, range: 0.02...0.35, step: 0.01, unit: "", onChange: {}, neutral: 0.09)
            case .wand:
                Text("Click the thing you want. The selection spreads from there until the "
                     + "picture stops matching — it stays inside whatever you pointed at.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: toggleSeeding) {
                    Text(isSeeding ? "Click the photo… (esc)" : "Pick a point on the photo")
                        .font(Theme.ui(11, .semibold)).foregroundColor(isSeeding ? Theme.base : Theme.ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(isSeeding ? Theme.glow : Theme.surface2)
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1)))
                }.buttonStyle(.plain)
                // TOLERANCE IS THE WHOLE CONTROL, and it is not guessable — measured on a real
                // frame, an isolated sea stack holds steady from 0.04 to 0.15 and then the fill
                // bursts into the sky. So the useful range is the low end, finely stepped, and the
                // top of the slider is deliberately short of "everything".
                ToneSlider(label: "Tolerance", value: $mask.wandTolerance, range: 0.01...0.5,
                           step: 0.005, unit: "", onChange: onChange, neutral: 0.10)
                ToneSlider(label: "Edge", value: $mask.wandSoftness, range: 0...1, step: 0.01,
                           unit: "", onChange: onChange, neutral: 0.25)
                ToneSlider(label: "Seed X", value: $mask.cx, range: 0...1, step: 0.005, unit: "", onChange: onChange)
                ToneSlider(label: "Seed Y", value: $mask.cy, range: 0...1, step: 0.005, unit: "", onChange: onChange)
            case .object:
                Text("Click the thing you want — it is selected to its edges, not by colour. Click "
                     + "what it missed to add it; ⌥-click what it took to take it away.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim)
                    .fixedSize(horizontal: false, vertical: true)
                if let objectStatus {
                    Text(objectStatus)
                        .font(Theme.mono(9)).foregroundColor(Theme.glow)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button(action: toggleTapping) {
                        Text(isTapping ? "Clicking the photo… (esc)" : "Add or take away")
                            .font(Theme.ui(11, .semibold)).foregroundColor(isTapping ? Theme.base : Theme.ink)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(isTapping ? Theme.glow : Theme.surface2)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1)))
                    }.buttonStyle(.plain)
                    Button(action: clearTaps) {
                        Text("Clear").font(Theme.ui(11, .semibold)).foregroundColor(Theme.inkDim)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.surface2)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1)))
                    }.buttonStyle(.plain)
                    .disabled(mask.objectInclude.isEmpty && mask.objectExclude.isEmpty)
                }
                if !mask.objectInclude.isEmpty {
                    Text("\(mask.objectInclude.count) in · \(mask.objectExclude.count) out · ⌘Z undoes a tap")
                        .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                }
            case .radial:
                ToneSlider(label: "Center X", value: $mask.cx, range: 0...1, step: 0.01, unit: "", onChange: onChange)
                ToneSlider(label: "Center Y", value: $mask.cy, range: 0...1, step: 0.01, unit: "", onChange: onChange)
                ToneSlider(label: "Size", value: $mask.radius, range: 0.05...1.2, step: 0.01, unit: "", onChange: onChange, neutral: 0.35)
                ToneSlider(label: "Softness", value: $mask.softness, range: 0...1, step: 0.01, unit: "", onChange: onChange)
            case .linear:
                ToneSlider(label: "Center X", value: $mask.cx, range: 0...1, step: 0.01, unit: "", onChange: onChange)
                ToneSlider(label: "Center Y", value: $mask.cy, range: 0...1, step: 0.01, unit: "", onChange: onChange)
                ToneSlider(label: "Angle", value: $mask.angle, range: 0...360, step: 1, unit: "°", onChange: onChange)
                ToneSlider(label: "Softness", value: $mask.softness, range: 0...1, step: 0.01, unit: "", onChange: onChange)
            case .colorRange:
                // Hue picker (0…1 → the colour wheel) + how wide a band + edge softness.
                ToneSlider(label: "Hue", value: $mask.selCenter, range: 0...1, step: 0.005, unit: "", onChange: onChange, identity: .spectrum)
                ToneSlider(label: "Range", value: $mask.selRange, range: 0.01...0.5, step: 0.005, unit: "", onChange: onChange, neutral: 0.1)
                ToneSlider(label: "Softness", value: $mask.selSoftness, range: 0...0.3, step: 0.005, unit: "", onChange: onChange)
            case .luminance:
                ToneSlider(label: "Brightness", value: $mask.selCenter, range: 0...1, step: 0.01, unit: "", onChange: onChange, identity: .exposure)
                ToneSlider(label: "Range", value: $mask.selRange, range: 0.01...0.5, step: 0.005, unit: "", onChange: onChange, neutral: 0.1)
                ToneSlider(label: "Softness", value: $mask.selSoftness, range: 0...0.3, step: 0.005, unit: "", onChange: onChange)
            case .skin:
                Text(mask.instanceId == nil
                     ? (subjectIsPerson
                        ? "Skin tones within the detected person, fair across complexions."
                        : "Skin tones — but no person was detected in this frame, so this has nothing to narrow.")
                     : "Skin tones within \(mask.instanceLabel ?? "this person") only — nobody else's.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim).fixedSize(horizontal: false, vertical: true)
                // WHOSE skin, when the frame offers a choice. On a frame with three people a
                // skin edit lands on all of them unless it is told otherwise, and brightening
                // the bride must not also brighten the groom. Hidden with one person — a picker
                // with one real answer is furniture.
                if people.count > 1 {
                    HStack {
                        Text("Whose skin").font(Theme.ui(11)).foregroundColor(Theme.inkDim)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { mask.instanceId ?? "" },
                            set: { chosen in
                                if let person = people.first(where: { $0.id == chosen }) {
                                    mask.instanceId = person.id
                                    mask.instanceLabel = person.label
                                    mask.instanceBox = person.boundingBox
                                    mask.instanceKind = person.kind
                                    if mask.name == nil || mask.name?.hasPrefix("Skin") == true {
                                        mask.name = "Skin — \(person.label)"
                                    }
                                } else {
                                    mask.instanceId = nil; mask.instanceLabel = nil
                                    mask.instanceBox = nil; mask.instanceKind = nil
                                    if mask.name?.hasPrefix("Skin") == true { mask.name = nil }
                                }
                                onChange()
                            })) {
                            Text("Everyone").tag("")
                            ForEach(people, id: \.id) { person in
                                Text(person.label).tag(person.id)
                            }
                        }
                        .pickerStyle(.menu).labelsHidden().frame(maxWidth: 170)
                    }
                }
                ToneSlider(label: "Tolerance", value: $mask.selRange, range: 0.02...0.18, step: 0.005, unit: "", onChange: onChange, neutral: 0.06)
            case .background:
                Text("Everything except the detected subject — darken or desaturate it to make the subject pop.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim).fixedSize(horizontal: false, vertical: true)
            case .subject:
                // SAYS WHAT WAS ACTUALLY FOUND. This read "The detected person" unconditionally,
                // over a mask that is whatever Vision found most salient — and on the frame this was
                // reported against, that was a sea stack. Applying the person-shaped preset to it
                // (+0.3 EV) put a white rim around the rock, which is a surprising result only
                // because the card had promised a person.
                Text(subjectIsPerson
                     ? "The detected person — lift, model, or recover them without touching the scene."
                     : "The main object \(Branding.displayName) could isolate — not a person in this frame, so lift it gently: a large exposure change through a soft edge shows as a halo.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim).fixedSize(horizontal: false, vertical: true)
            case .instance:
                Text("Just this one — everything else in the frame is untouched.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim).fixedSize(horizontal: false, vertical: true)
            case .sky:
                Text("The detected sky — darken it, cool it, or bring the weather in, without touching the land.")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkDim).fixedSize(horizontal: false, vertical: true)
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)

            // MODIFIERS — the same two on every mask, whatever defines its region. `.skin` and
            // `.background` used to be separate mask kinds, which is what made these unavailable
            // everywhere else: "the highlights within this person" or "everything except the
            // reds" had no way to be said.
            Toggle(isOn: $mask.invert) {
                Text("Invert — adjust everything else")
                    .font(Theme.ui(11)).foregroundColor(Theme.inkDim)
            }
            .toggleStyle(.switch).tint(Theme.glow)
            .onChange(of: mask.invert) { onChange() }

            HStack(spacing: 6) {
                Text("REFINE").font(Theme.mono(9)).tracking(1.2).foregroundColor(Theme.inkFaint)
                Spacer()
                Picker("", selection: $mask.refinement) {
                    Text("Off").tag(UserMaskVM.Refinement.none)
                    Text("Colour").tag(UserMaskVM.Refinement.colour)
                    Text("Light").tag(UserMaskVM.Refinement.luminance)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 170).controlSize(.small)
                .onChange(of: mask.refinement) { onChange() }
            }
            .help("Narrow this mask to pixels that are also a certain colour or brightness")

            if mask.refinement != .none {
                ToneSlider(label: mask.refinement == .colour ? "Hue" : "Brightness",
                           value: $mask.refineCenter, range: 0...1, step: 0.005, unit: "",
                           onChange: onChange,
                           identity: mask.refinement == .colour ? .spectrum : .exposure)
                ToneSlider(label: "Range", value: $mask.refineRange, range: 0.01...0.5,
                           step: 0.005, unit: "", onChange: onChange, neutral: 0.12)
                ToneSlider(label: "Softness", value: $mask.refineSoftness, range: 0...0.3,
                           step: 0.005, unit: "", onChange: onChange)
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)
            // Built from the SAME list the auto-mask panel uses, rather than a hand-written
            // subset. These two editors had drifted: the auto masks offered six adjustments and
            // hand-drawn ones offered three, so half the renderer's local capability was
            // unreachable on the masks people actually draw. Driving both from
            // `maskAdjustmentSpecs` is what stops that happening again — add a control there and
            // it appears in both places, with the same range and the same label.
            ForEach(AppState.maskAdjustmentSpecs, id: \.key) { spec in
                ToneSlider(label: spec.label,
                           value: Binding(get: { mask[adjustment: spec.key] },
                                          set: { mask[adjustment: spec.key] = $0 }),
                           range: spec.range,
                           step: spec.key == "exposure_ev" ? 0.05 : 1,
                           unit: spec.unit,
                           onChange: onChange,
                           identity: ToneIdentity.adjustment(spec.key),
                           onDragging: { $0 ? onAdjustBegin() : onAdjustEnd() })
            }
            ToneSlider(label: "Tightness", value: $mask.tightness, range: 0...100, step: 1, unit: "", onChange: onChange)
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Theme.surface.opacity(0.6))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke((isPainting || isSelected) ? Theme.glow : Theme.glow.opacity(0.4),
                            lineWidth: (isPainting || isSelected) ? 1.5 : 1))
        )
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
    }
}
