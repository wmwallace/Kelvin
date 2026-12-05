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

/// The edit panel: the photograph's details, the candidates, the looks, the masks and the sliders.
///
/// Its own view so its body is its own dependency scope (D23). As a computed property of
/// `ContentView` it was part of the ROOT body, and the root re-evaluated on every brush dab and
/// every mask-slider tick because this panel reads `userMasks` — rebuilding the filmstrip's
/// arguments (the visible photos three times, the grouping twice) and the footer's export scope on
/// each one. Now a dab re-evaluates this panel and leaves the canvas column and the strip alone.
struct SidebarPanel: View {
    @Bindable var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View { sidebar }

    /// What the camera recorded. Read-only — this is the photograph's own history, not something
    /// to edit, so it's presented as a record rather than as controls.
    private var capturePanel: some View {
        let c = appState.capture
        return VStack(alignment: .leading, spacing: 7) {
            if let camera = c.camera {
                Text(camera).font(Theme.ui(12, .medium)).foregroundColor(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let lens = c.lens {
                Text(lens).font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let summary = c.summaryText {
                Text(summary).font(Theme.mono(10)).foregroundColor(Theme.glow)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let bias = c.exposureBiasText {
                Text("Exposure bias " + bias).font(Theme.mono(9)).foregroundColor(Theme.inkDim)
            }
            if let size = c.dimensionsText {
                Text(size).font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
            }
            if let date = c.captured {
                Text(DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))
                    .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
            }
            // SAY WHY THERE IS NO LOCATION, when the camera tried and failed. Silence here is
            // indistinguishable from the app not having looked — and on the shoot this was tested
            // against, all 110 frames were exactly this case.
            if c.locationText == nil, c.positionStatus == .void {
                Text("No position recorded — the camera wrote an empty GPS tag")
                    .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let location = c.locationText {
                // WHERE, AND A WAY OUT TO A MAP — deliberately as a hand-off rather than a map
                // drawn in this window.
                //
                // MapKit renders by fetching tiles from Apple, so an inline map would send this
                // photograph's coordinates off the machine every time you opened the panel. The
                // first line of CLAUDE.md is "Everything runs on-device. No cloud, no account, no
                // upload", and a location is the most sensitive single field in the file. Handing
                // off means Kelvin itself never makes the request: nothing leaves until you click,
                // and then it is Maps doing it, visibly, because you asked.
                //
                // Which is also why the button says "Show in Maps" instead of just being a
                // clickable coordinate. An affordance that quietly leaves the app is the thing
                // being avoided here.
                VStack(alignment: .leading, spacing: 3) {
                    // The name first when there is one, the degrees underneath it always. The name
                    // is a lookup that can fail or be switched off (D14); the coordinate is what the
                    // camera actually recorded, and it never stops being the ground truth.
                    // SEVERAL LINES, not one guessed name. No single placemark field is reliably
                    // the answer — at Sunriver, `locality` says "Bend", `areasOfInterest` says
                    // "Deschutes National Forest", and "Sunriver" is in none of them. Showing the
                    // town, the feature, the road and the postcode lets a photographer recognise
                    // the place from whichever of those they know.
                    if let detail = appState.capture.location
                        .flatMap({ PlaceNames.shared.cachedDetail(for: $0) }) {
                        Text(detail.name).font(Theme.ui(11, .medium)).foregroundColor(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        let extras = [detail.area, detail.street, detail.postalCode].compactMap { $0 }
                        if !extras.isEmpty {
                            Text(extras.joined(separator: " · "))
                                .font(Theme.mono(9)).foregroundColor(Theme.inkDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text(location).font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                        .textSelection(.enabled)
                    // THE MAP IS DRAWN HERE, not handed off to Maps.app.
                    //
                    // It was a "Show in Maps" link, on the reasoning that an inline map would send
                    // coordinates to Apple and the app made no calls. D14 changed that premise —
                    // place names already ask Apple where this is — so the honest question became
                    // which kind of map, and the answer is a STILL one. An interactive `Map` streams
                    // tiles for wherever it is panned, for as long as the panel is open; a snapshot
                    // asks once for one fixed frame and is cached. Same shape of request as the name
                    // beside it, governed by the same switch.
                    if let point = c.location, let map = PlaceMaps.shared.image(for: point) {
                        // The still map answers "where", and clicking it hands off to Maps for the
                        // things a still cannot do — panning out, switching to satellite, getting
                        // directions. Inline for the glance, Maps for the exploration.
                        let picture = Image(nsImage: map)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Theme.hairline.opacity(0.8), lineWidth: 1))
                        if let url = c.mapURL {
                            Link(destination: url) { picture }
                                .buttonStyle(.plain)
                                .help("Open this location in Maps")
                                .accessibilityLabel(PlaceNames.shared.cachedName(for: point)
                                                    .map { "Map of \($0). Opens in Maps." }
                                                    ?? "Map of where this was taken. Opens in Maps.")
                        } else {
                            picture
                        }
                    }
                }
            }
            // WHAT THE MODEL SAW, in its own words, with the rest of the facts about the photograph
            // rather than buried under the candidates.
            //
            // It reads as a caption because that is what it is, and it is the text that would go
            // into a delivered file's description field if that ever ships. Marked as a reading
            // rather than presented as fact: everything else in this panel was recorded by the
            // camera, and this one line was guessed by a 2B model.
            if let note = appState.perception?.notes, !note.isEmpty {
                Divider().overlay(Theme.hairline.opacity(0.5)).padding(.vertical, 2)
                Text(note)
                    .font(Theme.ui(11))
                    .foregroundColor(Theme.inkDim)
                    .fixedSize(horizontal: false, vertical: true)
                Text("KELVIN'S READING")
                    .font(Theme.mono(8)).tracking(1.2).foregroundColor(Theme.inkFaint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Selectable HERE and not app-wide: enabling it globally let text selection swallow
        // clicks meant for buttons and sliders. This panel is the one place with values worth
        // pasting somewhere else — a lens name, coordinates, the pixel dimensions.
        .textSelection(.enabled)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Theme.surface.opacity(0.5))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.hairline.opacity(0.6), lineWidth: 1))
        )
    }

    private func lookChip(_ look: LookPreset) -> some View {
        let on = appState.activeLookId == look.id
        return Button(action: { appState.applyLook(on ? nil : look.id) }) {
            Text(look.name)
                .font(Theme.ui(11, on ? .semibold : .regular))
                .foregroundColor(on ? Theme.base : Theme.ink)
                // ONE LINE, ALWAYS. Narrow the panel and "Golden hour", "Chrome slide" and
                // "Vintage warm" wrapped *inside* their capsules, so those chips became two lines
                // tall while their neighbours stayed one — a row of pills at two different heights,
                // which reads as a layout fault rather than a narrow panel. `FlowRow` already knows
                // how to move a chip to the next row; the chip's job is to have one honest width and
                // let it.
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(
                    Capsule().fill(on ? Theme.glow : Theme.surface2)
                        .overlay(Capsule().stroke(on ? Color.clear : Theme.hairline, lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
        // The chip settling into "on" is the same class of feedback as a candidate becoming
        // selected, and wears the same 0.14s.
        .animation(Motion.gated(Motion.quick, reduceMotion), value: on)
        .help(look.blurb)
    }

    private func editToolLabel(_ text: String, enabled: Bool, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10))
            Text(text).font(Theme.ui(11, .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundColor(enabled ? Theme.ink : Theme.inkFaint)
        // Tighter than the 12 it was. Three of these — Undo, Redo, Reset sliders — sit on one row,
        // and at a 280 pt panel the horizontal padding is the difference between the row fitting and
        // the row being clipped.
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7).fill(Theme.surface2.opacity(enabled ? 1 : 0.4))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1))
        )
    }

    /// The mask buttons are a 3×3 grid of near-identical capsules, and "+ Luma" next to "+ Skin"
    /// next to "+ Colour" is a paragraph to be read rather than a palette to be reached into. The
    /// glyph says what kind of selection you are about to make; the word stays because a picture
    /// of a mask type is not a name for one.
    static func addMaskLabel(_ text: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(Theme.inkDim)
            Text(text)
                .font(Theme.ui(11, .semibold)).foregroundColor(Theme.ink)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Theme.surface2)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.hairline, lineWidth: 1))
        )
    }

    private var sidebar: some View {
        let ch = appState.onEdit   // re-render on any slider change
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HistogramHost(preview: appState.preview)

                // DIRECTLY UNDER THE HISTOGRAM, which is where the facts about a photograph belong:
                // the two things here that are not controls, together, above everything you reach
                // for. It sat last, below the entire mask kit, and was reported as "collapsed by
                // default" when it had been `defaultOpen: true` all along — nine sections and a long
                // scroll between the photograph and the facts about it is indistinguishable from
                // being folded away. Position was the bug, not the fold state.
                if appState.capture.camera != nil || appState.capture.summaryText != nil
                    || appState.perception != nil {
                    CollapsibleSection("Photo", icon: "camera", defaultOpen: true) { capturePanel }
                }

                HStack(spacing: 8) {
                    Button(action: appState.undo) { editToolLabel("Undo", enabled: appState.canUndo, icon: "arrow.uturn.backward") }
                        .buttonStyle(.plain).disabled(!appState.canUndo)
                        .keyboardShortcut("z", modifiers: .command)
                    Button(action: appState.redo) { editToolLabel("Redo", enabled: appState.canRedo, icon: "arrow.uturn.forward") }
                        .buttonStyle(.plain).disabled(!appState.canRedo)
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                    Spacer()
                    // "Reset sliders", not "Reset all": `resetToCandidate` restores the global
                    // adjustments, straighten, HSL, the look and the auto-mask dictionaries — and
                    // deliberately leaves hand-drawn masks and dust removal alone. Three brush masks
                    // surviving a button called "Reset all" is a broken promise; renaming the button
                    // is the honest fix, because silently deleting someone's masks would be worse.
                    Button(action: appState.resetToCandidate) { editToolLabel("Reset sliders", enabled: true, icon: "arrow.counterclockwise") }
                        .buttonStyle(.plain)
                }

                Group {
                CollapsibleSection("Candidates", icon: "rectangle.stack", defaultOpen: true) {
                // WHAT IT SAW, above what it proposes — so the panel reads as a chain of reasoning
                // rather than four options from nowhere.
                //
                // This is the app's only account of itself. Everything below is computed from the
                // read: if a candidate comes out wrong, this is what tells you whether the READ was
                // wrong ("golden hour" on an overcast morning) or the MAPPING was (a correct read
                // turned into the wrong numbers). Those are entirely different bugs and, without
                // this, indistinguishable from the outside.
                if let seen = appState.sceneSummary {
                    // The CATEGORICAL read only. The model's sentence moved up to the Photo panel
                    // with the rest of the facts about the photograph, and printing it in both
                    // places put the same line on screen twice, forty points apart.
                    //
                    // What stays here is what earns its place here: these are the tokens the engine
                    // actually branched on, so they explain why THESE four candidates and not others.
                    Text(seen.headline)
                        .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 4)
                }
                // WHEN KELVIN CHOSE THE OPENER, IT SAYS SO — the condition D18 attached to ever
                // opening a photograph off Natural. The sentence names the mechanism (measured
                // shadow structure, not the model, not a preference) so a wrong choice is
                // legible the way a wrong scene read is in the line above.
                if let chosen = appState.openedInByRule {
                    Text("Opened in \(chosen) — Kelvin chose it from this frame's measured shadow structure")
                        .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 4)
                }
                if let failure = appState.loadFailure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                        .padding(.vertical, 6)
                } else if appState.candidates.isEmpty {
                    // Say what's happening instead of leaving a hole. The photo is already on
                    // screen, so this is the only part still pending.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the scene…")
                            .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                    }
                    .padding(.vertical, 6)
                }
                VStack(spacing: 8) {
                    ForEach(appState.candidates) { candidate in
                        CandidateRow(candidate: candidate,
                                     isSelected: candidate.id == appState.selectedCandidateId) {
                            appState.pickCandidate(id: candidate.id)
                        }
                        .accessibilityIdentifier("candidate.\(candidate.id)")
                    }
                }
                }

                CollapsibleSection("Looks", icon: "camera.filters", trailing: appState.activeLookId == nil ? nil : "On") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(LookPreset.Group.allCases, id: \.self) { group in
                        let looks = LookPreset.library.filter { $0.group == group }
                        if !looks.isEmpty {
                            Text(group.rawValue.uppercased())
                                .font(Theme.mono(9)).tracking(1.4).foregroundColor(Theme.inkFaint)
                            FlowRow(looks.map(\.id)) { id in
                                if let look = LookPreset.named(id) {
                                    lookChip(look)
                                }
                            }
                        }
                    }
                    if appState.activeLookId != nil {
                        Button(action: { appState.applyLook(nil) }) {
                            Text("Clear look").font(Theme.ui(10, .semibold)).foregroundColor(Theme.inkDim)
                        }.buttonStyle(.plain)
                    }
                }
                }

                // LIGHT — white balance and tone together. They are one decision: how the frame
                // is exposed and coloured by its light source. Open by default because this is
                // what gets touched on essentially every photograph.
                CollapsibleSection("Light", icon: "sun.max", defaultOpen: true) {
                    LightSliders(appState: appState)
                }

                }
                Group {
                CollapsibleSection("Presence", icon: "sun.haze") {
                    PresenceSliders(appState: appState)
                }

                // COLOUR — the global pair and the per-colour mixer are the same decision at two
                // levels of detail, so they live together rather than as two headings.
                CollapsibleSection("Colour", icon: "paintpalette") {
                    ColourSliders(appState: appState)
                }

                CollapsibleSection("Geometry", icon: "crop.rotate") {
                    GeometrySliders(appState: appState)
                }

                CollapsibleSection("Masks", icon: "circle.dashed", trailing: appState.maskCountLabel) {
                VStack(spacing: 12) {
                    // The subjects Kelvin found, first — before the shapes you have to draw
                    // yourself. Picking a thing out of a list is the cheap path and it should be
                    // the one you meet first; the geometry below is the fallback for when the
                    // segmentation has not found what you meant.
                    if !appState.subjectInstances.isEmpty {
                        SubjectList(instances: appState.subjectInstances,
                                    maskedIds: appState.maskedInstanceIds,
                                    highlighted: $appState.highlightedInstanceId,
                                    onPick: appState.addInstanceMask)
                        // Point at the thing instead of reading its row. "Subject 2" names nothing
                        // until you have found it on the photograph, and by then you could have
                        // clicked it.
                        Button {
                            appState.pickingInstance.toggle()
                        } label: {
                            SidebarPanel.addMaskLabel(appState.pickingInstance
                                         ? "Click a subject on the photo… (esc)"
                                         : "Select a subject on the photo",
                                         icon: "hand.point.up.left")
                        }
                        .buttonStyle(.plain)
                        .help("Click something in the picture to mask it. \(Branding.displayName) only finds "
                              + "subjects that stand out from their background.")
                    }
                    // Auto-detected masks (subject / sky): toggle + strength.
                    ForEach(appState.baseMaskIds, id: \.self) { mid in
                        MaskControl(
                            name: mid.capitalized,
                            isOn: Binding(get: { appState.maskEnabled[mid] ?? true },
                                          set: { appState.maskEnabled[mid] = $0 }),
                            strength: Binding(get: { appState.maskStrength[mid] ?? 100 },
                                              set: { appState.maskStrength[mid] = $0 }),
                            onChange: appState.onEdit,
                            maskId: mid,
                            adjustment: { key in appState.maskAdjustmentBinding(mid, key) },
                            feather: appState.maskFeatherBinding(mid),
                            tightness: appState.maskTightnessBinding(mid),
                            invert: appState.maskInvertBinding(mid),
                            onReset: { appState.resetMask(mid) },
                            // Selectable, like every other mask. Without this an auto mask could
                            // be shown by the overlay but never named by the selection, so the
                            // sky came up red with nothing to click and no way to clear it.
                            isSelected: appState.selectedMask == .auto(mid),
                            onSelect: {
                                // The eye is "show me this one", so it arms the overlay as well as
                                // selecting. Clicking the same eye again clears the selection, and
                                // with nothing selected the overlay draws nothing — which is the
                                // off switch the auto masks never had.
                                if appState.selectedMask == .auto(mid) {
                                    appState.selectedMask = nil
                                } else {
                                    appState.selectedMask = .auto(mid)
                                    appState.showMaskOverlay = true
                                }
                                appState.onEdit()
                            },
                            onAdjustBegin: { appState.isAdjustingMaskTone = true },
                            onAdjustEnd: { appState.isAdjustingMaskTone = false; appState.onEdit() })
                    }
                    // Hand-drawn masks: gradient geometry or brush strokes + local adjustments.
                    // Identity bindings, not `ForEach($appState.userMasks)` — see
                    // `userMaskBinding(fallback:)` for the crash the element bindings caused.
                    ForEach(appState.userMasks) { m in
                        UserMaskEditor(
                            mask: appState.userMaskBinding(fallback: m), onChange: appState.onEdit,
                            onDelete: { appState.removeUserMask(m.id) },
                            isSelected: appState.selectedUserMaskId == m.id,
                            // `onEdit()` is what rebuilds the render, and the render is what
                            // chooses the overlay bitmap — without it the red stayed on the
                            // previously selected mask until you happened to nudge a slider.
                            onSelect: { appState.selectedUserMaskId = m.id; appState.onEdit() },
                            onToggleSelected: { appState.toggleMaskSelection(m.id) },
                            isPainting: appState.paintingMaskId == m.id,
                            togglePaint: { appState.paintingMaskId = (appState.paintingMaskId == m.id) ? nil : m.id },
                            clearStrokes: { appState.clearStrokes(m.id) },
                            brushRadius: Binding(get: { appState.brushRadius },
                                                 set: { appState.brushRadius = $0 }),
                            brushMode: Binding(get: { appState.brushErases },
                                               set: { appState.brushErases = $0 }),
                            isSeeding: appState.seedingMaskId == m.id,
                            toggleSeeding: {
                                appState.seedingMaskId = (appState.seedingMaskId == m.id) ? nil : m.id
                            },
                            isTapping: appState.tappingMaskId == m.id,
                            toggleTapping: {
                                appState.tappingMaskId = (appState.tappingMaskId == m.id) ? nil : m.id
                            },
                            clearTaps: { appState.clearObjectTaps(m.id) },
                            objectStatus: m.kind == .object ? appState.objectStatusLine : nil,
                            hasPerson: appState.hasPerson,
                            subjectIsPerson: appState.subjectIsPerson,
                            hasSky: appState.hasSky,
                            people: appState.subjectInstances.filter { $0.kind == .person },
                            onSavePreset: { appState.promptSaveMaskPreset(m) },
                            onAdjustBegin: { appState.isAdjustingMaskTone = true },
                            // `onEdit` re-renders with the overlay back — the auto-mask path above always did, and
                            // without it the red stayed hidden after release, contrary to `isAdjustingMaskTone`.
                            onAdjustEnd: { appState.isAdjustingMaskTone = false; appState.onEdit() },
                            canMoveUp: appState.userMasks.first?.id != m.id,
                            canMoveDown: appState.userMasks.last?.id != m.id,
                            onMoveUp: { appState.moveUserMask(m.id, by: -1) },
                            onMoveDown: { appState.moveUserMask(m.id, by: 1) })
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        // The "+" used to be repeated on all eight buttons. Said once over the
                        // grid it costs a line and buys every button back the width its glyph
                        // needs — and the row stops reading as a list of things called "+ Luma".
                        Text("ADD A MASK — PICK WHAT DEFINES THE REGION")
                            .font(Theme.mono(9)).tracking(1.4).foregroundColor(Theme.inkFaint)
                        HStack(spacing: 6) {
                            Button(action: { appState.addUserMask(.radial) }) { SidebarPanel.addMaskLabel("Radial", icon: "circle.circle") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.linear) }) { SidebarPanel.addMaskLabel("Grad", icon: "rectangle.tophalf.filled") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.brush) }) { SidebarPanel.addMaskLabel("Brush", icon: "paintbrush") }.buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            Button(action: { appState.addUserMask(.colorRange) }) { SidebarPanel.addMaskLabel("Colour", icon: "eyedropper") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.luminance) }) { SidebarPanel.addMaskLabel("Luma", icon: "circle.lefthalf.filled") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.skin) }) { SidebarPanel.addMaskLabel("Skin", icon: "face.smiling") }.buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            Button(action: { appState.addUserMask(.subject) }) { SidebarPanel.addMaskLabel("Subject", icon: "person.fill") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.background) }) { SidebarPanel.addMaskLabel("Background", icon: "photo") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.sky) }) { SidebarPanel.addMaskLabel("Sky", icon: "cloud.sun") }.buttonStyle(.plain)
                        }
                        // The wand sits beside Colour rather than with the automatic masks, because
                        // that is what it is the other half of: Colour takes every matching pixel in
                        // the frame, the wand takes the one connected thing you point at. It is the
                        // answer for everything Vision will not segment — a sea stack, a headland,
                        // a wall — which is most of a landscape.
                        //
                        // Object is the wand's object-aware sibling, so it sits beside it: the wand
                        // follows colour and leaks where the rock meets its own shade; this stops at
                        // the edge of the thing. Shown on every Mac, and SAYS when it cannot work —
                        // a missing button is a feature nobody learns exists, a dead one is a bug.
                        HStack(spacing: 6) {
                            Button(action: { appState.addUserMask(.wand) }) { SidebarPanel.addMaskLabel("Wand", icon: "wand.and.stars") }.buttonStyle(.plain)
                            Button(action: { appState.addUserMask(.object) }) {
                                SidebarPanel.addMaskLabel("Object", icon: "hand.tap")
                            }
                            .buttonStyle(.plain)
                            .disabled(appState.objectSelection == .unsupported)
                            .opacity(appState.objectSelection == .unsupported ? 0.45 : 1)
                            .help(appState.objectSelection == .unsupported
                                  ? "Selecting an object by tapping it needs macOS 27"
                                  : "Select an object by clicking it — Apple's segmentation, on this Mac")
                            Spacer(minLength: 0)
                        }
                        if appState.objectSelection == .unsupported {
                            Text("Object needs macOS 27.")
                                .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                        }
                        // Presets: the same masks with the settings already in them. Built-ins
                        // ship a few honest starting points; the star of the show is "save as
                        // preset" on any mask you have tuned, which lands in these menus.
                        Text("OR START FROM A PRESET")
                            .font(Theme.mono(9)).tracking(1.4).foregroundColor(Theme.inkFaint)
                            .padding(.top, 4)
                        HStack(spacing: 6) {
                            ForEach(MaskPreset.grouped(withCustom: appState.customMaskPresets), id: \.label) { group in
                                Menu {
                                    ForEach(group.presets) { preset in
                                        Button(preset.name) { appState.addPresetMask(preset) }
                                    }
                                    let customs = group.presets.filter { !$0.builtIn }
                                    if !customs.isEmpty {
                                        Divider()
                                        Menu("Remove a saved preset") {
                                            ForEach(customs) { preset in
                                                Button(preset.name, role: .destructive) {
                                                    appState.deleteMaskPreset(preset.id)
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    SidebarPanel.addMaskLabel(group.label, icon: group.icon)
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                            }
                        }
                    }
                }
                // A new mask panel is tall, and it lands above the buttons you just clicked, which
                // pushes them down the panel. Fading it in over the layout move is the difference
                // between "where did the buttons go" and seeing what arrived. Keyed on the COUNT:
                // adjusting a mask must never animate anything.
                .animation(Motion.gated(Motion.quick, reduceMotion), value: appState.userMasks.count)
                }

                CollapsibleSection("Repair", icon: "bandage",
                                   trailing: appState.healSpots.isEmpty ? nil
                                           : "\(appState.healSpots.count) healed") {
                // The tool is a mode, so it says plainly whether it has the canvas. The old control
                // here was a switch that patched whatever a detector had found; the detector never
                // worked (see `SpotHeal`), so the switch was the "appears to work and does nothing"
                // failure. Pointing at the blemish yourself is the part that always worked.
                Toggle(isOn: $appState.healToolActive) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Heal tool").font(Theme.ui(13, .medium)).foregroundColor(Theme.ink)
                        Text(appState.healToolActive
                             ? "Click a blemish to patch it from nearby pixels"
                             : "Touch up dust, specks and small distractions")
                            .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                    }
                }
                .toggleStyle(.switch).tint(Theme.glow)

                if appState.healToolActive {
                    ToneSlider(label: "Heal size",
                               value: Binding(get: { appState.healRadius },
                                              set: { appState.healRadius = $0 }),
                               range: 0.003...0.08, step: 0.001, unit: "",
                               onChange: {}, neutral: 0.012)
                    Text("[ and ] resize · ⌥-click a patch to remove it")
                        .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                }

                if !appState.healSpots.isEmpty {
                    HStack {
                        Text("\(appState.healSpots.count) spot\(appState.healSpots.count == 1 ? "" : "s") healed")
                            .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                        Spacer()
                        Button("Clear all") { appState.clearHealSpots() }
                            .buttonStyle(.plain).controlSize(.small)
                            .font(Theme.ui(11)).foregroundColor(Theme.inkDim)
                    }
                    Text("⌘Z undoes the last one · hold Compare to see them back")
                        .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                }
                }

                }
            }
            .padding(20)
        }
    }

    /// A sidebar section that can be folded away, remembering its state between launches.
    ///
    /// The panel had eleven sections stacked in one scroll, every one of them always open. Most of
    /// them are not touched on most photos, so reaching the ones that are meant scrolling past the
    /// rest — and the sheer wall of controls is the thing that makes an editor feel heavy. Folded
    /// by default, the panel shows what you actually reach for and hides the rest until asked.
    private struct CollapsibleSection<Content: View>: View {
        let title: String
        /// One SF Symbol per section. Folded, the panel is nine near-identical rows of tracked-out
        /// capitals; a glyph gives each row a silhouette, so the section you want is found by shape
        /// before the word is read. It is drawn faint and fixed-width on purpose — a label that has
        /// to compete with its own icon has been made harder to read, not easier.
        let icon: String
        var trailing: String?
        var accent: Bool = false
        @AppStorage private var isOpen: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ViewBuilder let content: () -> Content

        init(_ title: String, icon: String, trailing: String? = nil, accent: Bool = false,
             defaultOpen: Bool = false, @ViewBuilder content: @escaping () -> Content) {
            self.title = title
            self.icon = icon
            self.trailing = trailing
            self.accent = accent
            // Keyed by title so a section keeps its state across launches. Sections a photographer
            // opens once tend to be ones they want open every time.
            self._isOpen = AppStorage(wrappedValue: defaultOpen, "sidebar.section.\(title)")
            self.content = content
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                Button {
                    withAnimation(Motion.gated(Motion.quick, reduceMotion)) { isOpen.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Theme.inkFaint)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                        Image(systemName: icon)
                            .font(.system(size: 10))
                            .foregroundColor(isOpen ? Theme.inkDim : Theme.inkFaint)
                            // Fixed width so every title starts on the same left edge whatever the
                            // glyph is; the column of words has to stay a column.
                            .frame(width: 13)
                        Text(title.uppercased())
                            .font(Theme.mono(10, .semibold)).tracking(2)
                            .foregroundColor(isOpen ? Theme.ink : Theme.inkDim)
                        Spacer()
                        if let trailing {
                            Text(trailing.uppercased())
                                .font(Theme.mono(9, .semibold)).tracking(1.5)
                                .foregroundColor(Theme.glow)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Capsule().fill(Theme.glow.opacity(0.14)))
                        }
                    }
                    .contentShape(Rectangle())    // the whole row is the target, not just the text
                }
                .buttonStyle(.plain)

                // Fade rather than slide: the section below is already moving to make room, and
                // two things travelling at once for one click is one too many.
                if isOpen { content().transition(.opacity) }
            }
        }
    }

    // MARK: File panels

}

// MARK: - Candidate row


// MARK: - Slider sections
//
// Each section is its own View, and the reason is invalidation rather than tidiness. SwiftUI
// re-evaluates a body when something it READ has changed; with these inline in `sidebar`, the
// sidebar — and through it the whole of `ContentView.body`, the footer and the filmstrip — read
// `appState.edit`, and every tick of every slider drag rebuilt the entire window. Measured during an
// automated drag: the window's body evaluation and layout were most of a 170 ms stall per tick. Each
// of these reads the edit state on its own, so a tick invalidates the one section being dragged.

private struct LightSliders: View {
    @Bindable var appState: AppState
    var body: some View {
        VStack(spacing: 14) {
            ToneSlider(label: "Temp", value: appState.temperatureBinding, range: 2500...9500, step: 10, unit: " K", onChange: appState.onEdit, identity: .temperature, neutral: 6500)
            ToneSlider(label: "Tint", value: $appState.edit.tint, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .tint)
            Divider().overlay(Theme.hairline).padding(.vertical, 2)
            ToneSlider(label: "Exposure", value: $appState.edit.exposureEV, range: -5...5, step: 0.05, unit: " EV", onChange: appState.onEdit, identity: .exposure)
            ToneSlider(label: "Contrast", value: $appState.edit.contrast, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .contrast)
            // RECOVERY ONLY, exactly as the masked version already is. `CIHighlightShadowAdjust`
            // documents its highlight amount as 0…1 with 1.0 meaning no change, so the
            // renderer's `1.0 + highlights/100` clamps for every positive value and does
            // nothing — measured at ΔE 0.0 when this was found on the mask panel. The
            // global slider went through byte-identical code and was left at full range,
            // so half its travel moved a number and not the photograph.
            ToneSlider(label: "Highlight recovery", value: $appState.edit.highlights, range: -100...0, step: 1, unit: "", onChange: appState.onEdit, identity: .highlights)
            ToneSlider(label: "Shadows", value: $appState.edit.shadows, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .shadows)
            ToneSlider(label: "Whites", value: $appState.edit.whites, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .highlights)
            ToneSlider(label: "Blacks", value: $appState.edit.blacks, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .shadows)
        }
    }
}

private struct PresenceSliders: View {
    @Bindable var appState: AppState
    var body: some View {
        VStack(spacing: 14) {
            ToneSlider(label: "Texture", value: $appState.edit.texture, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .presence)
            ToneSlider(label: "Clarity", value: $appState.edit.clarity, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .presence)
            ToneSlider(label: "Dehaze", value: $appState.edit.dehaze, range: 0...100, step: 1, unit: "", onChange: appState.onEdit, identity: .presence)
            // Fusion lives in Presence but is not one: it opens the shadows and holds the
            // highlights, so it wears the shadow rail rather than the haze one.
            ToneSlider(label: "Fusion", value: $appState.edit.fusion, range: 0...100, step: 1, unit: "", onChange: appState.onEdit, identity: .shadows)
        }
    }
}

private struct ColourSliders: View {
    @Bindable var appState: AppState
    var body: some View {
        VStack(spacing: 14) {
            ToneSlider(label: "Vibrance", value: $appState.edit.vibrance, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .saturation(hue: nil))
            ToneSlider(label: "Saturation", value: $appState.edit.saturation, range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .saturation(hue: nil))
        }
        VStack(spacing: 12) {
            Divider().overlay(Theme.hairline).padding(.vertical, 2)
            HStack(spacing: 6) {
                ForEach(appState.hslBands, id: \.self) { band in
                    Circle().fill(ContentView.bandColor(band))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(appState.hslBand == band ? Theme.ink : Theme.hairline,
                                                 lineWidth: appState.hslBand == band ? 2.5 : 1))
                        .overlay(Circle().stroke(.white.opacity(appState.hsl[band] != nil ? 0.9 : 0), lineWidth: 1).padding(3))
                        .onTapGesture { appState.hslBand = band }
                }
            }
            // The mixer's rails follow the selected band, so the panel shows which colour is
            // under the knife — the swatch row above says which band, not what it does.
            ToneSlider(label: "Hue", value: appState.hslBinding(\.h), range: -100...100, step: 1, unit: "", onChange: appState.onEdit,
                       identity: .hueShift(center: ToneIdentity.bandHue(appState.hslBand)))
            ToneSlider(label: "Saturation", value: appState.hslBinding(\.s), range: -100...100, step: 1, unit: "", onChange: appState.onEdit,
                       identity: .saturation(hue: ToneIdentity.bandHue(appState.hslBand)))
            ToneSlider(label: "Luminance", value: appState.hslBinding(\.l), range: -100...100, step: 1, unit: "", onChange: appState.onEdit, identity: .exposure)
        }
    }
}

private struct GeometrySliders: View {
    @Bindable var appState: AppState
    var body: some View {
        VStack(spacing: 12) {
            ToneSlider(label: "Straighten", value: $appState.straighten, range: -15...15, step: 0.1, unit: "°", onChange: appState.onEdit)
            Button(action: appState.autoStraighten) { SidebarPanel.addMaskLabel("Auto-level horizon", icon: "level") }
                .buttonStyle(.plain)
        }
    }
}

/// The footer's temperature readout, as its own view for the reason the slider sections are: it
/// reads `activeTemperature`, which moves on every tick of a temperature drag, and read inline it
/// took the whole of `ContentView.body` with it on every one.
struct TemperatureLabel: View {
    @Bindable var appState: AppState
    var body: some View {
        let temp = appState.activeTemperature
        Text(temp.map { "\(KelvinScale.readout($0)) K" } ?? "as-shot")
            .font(Theme.mono(12))
            .foregroundColor(temp.map(KelvinScale.color) ?? Theme.inkDim)
    }
}

/// Same reasoning, for the rail under it.
struct LiveTemperatureRail: View {
    @Bindable var appState: AppState
    var body: some View {
        TemperatureRail(marks: appState.activeTemperature.map { [($0, true)] } ?? [])
    }
}
