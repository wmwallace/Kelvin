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

// MARK: - Tone slider (instrument readout)

/// What a control *does*, said in colour and light. Every slider used to be the same orange track,
/// so Temp and Contrast were the same object with different words on top; the rail under the knob
/// makes the action legible before the label is read.
///
/// The identity describes the ACTION, never the value — the value stays in the knob position and
/// the monospaced readout, so nothing here is the only way to read the control.
/// Equatable so `ToneSlider` can be skipped when nothing about it changed — see the wrapper there.
enum ToneIdentity: Equatable {
    /// Geometry, softness, feather: no honest reading in light. Left exactly as it was — a rail
    /// that says nothing is decoration, and decoration in a darkroom panel costs attention the
    /// photograph should be getting.
    case plain
    case temperature
    case tint
    case exposure
    case contrast
    /// Highlights and Shadows both brighten to the right, as the knob does. What separates them is
    /// which end of the scale they work in, so that — not direction — is what the rails show.
    case highlights
    case shadows
    /// Chroma rising left to right. `hue` nil means every hue at once, i.e. the global pair.
    case saturation(hue: Double?)
    /// The mixer rotating one band: the rail is that band and the neighbours it can reach.
    case hueShift(center: Double)
    /// The whole hue circle as a selection axis (the colour-range mask picks a point on it).
    case spectrum
    /// Haze → definition. The quietest of the family on purpose: clarity and texture are small
    /// effects, and a loud rail would oversell them.
    case presence

    /// Hue angles for the mixer's eight bands. Deliberately not derived from `bandColor` — that
    /// vends system colours for the swatches, and a rail has to interpolate toward a band's
    /// neighbours, which needs an angle rather than a swatch.
    static func bandHue(_ band: String) -> Double {
        switch band {
        case "red":    return 0
        case "orange": return 30
        case "yellow": return 55
        case "green":  return 120
        case "aqua":   return 185
        case "blue":   return 225
        case "purple": return 280
        default:       return 320   // magenta
        }
    }

    /// The mask panel builds its sliders from `maskAdjustmentSpecs`, so it identifies them by key
    /// rather than at the call site.
    static func adjustment(_ key: String) -> ToneIdentity {
        switch key {
        case "exposure_ev":            return .exposure
        case "highlights":             return .highlights
        case "shadows":                return .shadows
        case "contrast":               return .contrast
        case "saturation", "vibrance": return .saturation(hue: nil)
        default:                       return .plain
        }
    }
}

/// The axis a slider's knob travels along, drawn as light.
///
/// It sits below the native track rather than behind it, for two reasons: the knob keeps its own
/// contrast against the system track no matter how dark the rail gets, and the gradient reads as a
/// scale the knob moves along instead of as a second value indicator. Everything is muted to
/// roughly the temperature rail's weight — the sidebar sits next to a photograph and must not
/// compete with it.
struct ToneRail: View {
    let identity: ToneIdentity

    private static let thickness: CGFloat = 4

    // A quiet, slightly desaturated palette: full-strength hues next to a near-black panel read as
    // toy UI, and the greys need more alpha than the colours to register at all.
    private static let greenTint   = Color(hex: 0x6FB98A)
    private static let neutralTint = Color(hex: 0xB6BCC5)
    private static let magentaTint = Color(hex: 0xC182B4)
    private static let ashDark     = Color(hex: 0x1C1F26)
    private static let ashMid      = Color(hex: 0x707783)
    private static let ashLight    = Color(hex: 0xE6E9EE)
    private static let flatGrey    = Color(hex: 0x7A8089)

    var body: some View {
        switch identity {
        case .plain:
            EmptyView()

        // The app's own Kelvin scale, oriented as the signature rail orients it: low K (amber) at
        // the left, high K (blue) at the right. Reusing it keeps one colour-temperature ramp in
        // the product rather than two that drift apart.
        case .temperature:
            bar(KelvinScale.gradient, opacity: 0.55)

        case .tint:
            bar(gradient([Self.greenTint, Self.neutralTint, Self.magentaTint]), opacity: 0.5)

        case .exposure:
            bar(gradient([Self.ashDark, Self.ashMid, Self.ashLight]), opacity: 0.7)

        // Contrast is the one control whose action is a *spread*, so the rail splits: flat and
        // identical at the left, opening toward black and white as the knob moves right.
        case .contrast:
            VStack(spacing: 1) {
                halfBar([Self.flatGrey, Color(hex: 0xA8AFB9), Color(hex: 0xF3F5F8)])
                halfBar([Self.flatGrey, Color(hex: 0x555B65), Color(hex: 0x0E1014)])
            }
            .accessibilityHidden(true)

        case .highlights:
            bar(gradient([Color(hex: 0x5C626C), Color(hex: 0xA9B0BA), Color(hex: 0xF1F3F6)]), opacity: 0.7)

        case .shadows:
            bar(gradient([Color(hex: 0x171A20), Color(hex: 0x4A5058), Color(hex: 0x9AA1AB)]), opacity: 0.7)

        // Constant brightness, rising chroma: grey at the left, colour at the right, which is the
        // whole of what the control does. Brightness is held flat on purpose so it cannot be
        // mistaken for one of the tonal rails.
        case .saturation(let hue):
            bar(Self.chromaRamp(hue: hue), opacity: 0.6)

        case .hueShift(let center):
            bar(gradient([Self.muted(center - 55), Self.muted(center), Self.muted(center + 55)]), opacity: 0.5)

        case .spectrum:
            bar(Self.spectrum, opacity: 0.45)

        // Stops bunched to the right: flat and hazy across most of the travel, separating only as
        // the effect starts to bite. Cool and stopping short of white, so it reads as atmosphere
        // clearing rather than as one more brightness ramp.
        case .presence:
            bar(LinearGradient(stops: [
                .init(color: Color(hex: 0x36404E), location: 0),
                .init(color: Color(hex: 0x414C5B), location: 0.55),
                .init(color: Color(hex: 0xA3B2C4), location: 1)
            ], startPoint: .leading, endPoint: .trailing), opacity: 0.6)
        }
    }

    private func bar(_ fill: some ShapeStyle, opacity: Double) -> some View {
        Capsule().fill(fill)
            .frame(height: Self.thickness)
            .opacity(opacity)
            .accessibilityHidden(true)
    }

    private func halfBar(_ colors: [Color]) -> some View {
        Capsule().fill(gradient(colors))
            .frame(height: (Self.thickness - 1) / 2)
            .opacity(0.85)
    }

    private func gradient(_ colors: [Color]) -> LinearGradient {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }

    /// A hue at instrument strength rather than screen-primary strength.
    private static func muted(_ degrees: Double) -> Color {
        let wrapped = degrees.truncatingRemainder(dividingBy: 360)
        return Color(hue: (wrapped < 0 ? wrapped + 360 : wrapped) / 360, saturation: 0.58, brightness: 0.88)
    }

    private static let spectrum = LinearGradient(
        colors: stride(from: 0.0, through: 360.0, by: 60.0).map { muted($0) },
        startPoint: .leading, endPoint: .trailing)

    /// Grey → colour at a fixed brightness. `hue` nil walks the whole circle, which is what the
    /// global pair actually touches; a single hue is the mixer working on one band.
    private static func chromaRamp(hue: Double?) -> LinearGradient {
        let stops = (0...8).map { i -> Color in
            let t = Double(i) / 8
            return Color(hue: hue.map { $0 / 360 } ?? t, saturation: 0.62 * t, brightness: 0.74)
        }
        return LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)
    }
}

/// A labelled slider.
///
/// DO NOT REACH FOR `.equatable()` HERE. It was tried, measured and removed. The theory was sound —
/// SwiftUI cannot tell whether a `Binding` changed, so dragging Exposure re-evaluates all fourteen
/// tone sliders and their rails — but wrapping the row in an `EquatableView` changed nothing, and an
/// `==` hard-coded to return `true` changed nothing either: 12,000 body evaluations across a
/// 120-step drag, with and without. SwiftUI declines the optimisation for a view holding dynamic
/// properties, and this one holds `@State`, `@Binding` and `@Environment`.
///
/// What the panel actually costs is laying out ~53 of these per displayed frame, and the only fix
/// that reaches it is finer-grained observation — `AppState` publishing 71 properties into one
/// 1300-line body — which is a refactor rather than a wrapper. See the profiling notes in
/// Diagnostics.swift.
struct ToneSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    let onChange: () -> Void
    /// Defaults to `.plain` so a control only claims a meaning when someone decided it has one.
    var identity: ToneIdentity = .plain
    /// Bumped by the double-click reset, and the ONLY thing the readout animates on.
    ///
    /// The obvious move — animating `value` back to neutral — is not available: `value` is bound
    /// straight to the render, so easing it would push a stream of intermediate recipes through
    /// the pipeline and put intermediate states into the undo history. The number therefore snaps,
    /// as does the knob, and only the readout's colour acknowledges the reset. Keying on a counter
    /// rather than on `value` also guarantees this can never fire mid-drag.
    /// Called with true when a drag starts and false when it ends. Used to hide the mask overlay
    /// for the duration, so the photograph is visible while it is being judged.
    var onDragging: (Bool) -> Void = { _ in }
    /// Where double-click sends this control. Defaults to zero for the signed ±100 scales, and is
    /// given explicitly by the ones whose neutral is elsewhere.
    var neutral: Double = 0
    @State private var resetTick = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The value, snapped to `step` on the way in. See the Slider below for why the stepping cannot
    /// live where it looks like it belongs.
    private var steppedValue: Binding<Double> {
        Binding(get: { value },
                set: { raw in
                    let snapped = (raw / step).rounded() * step
                    value = min(max(snapped, range.lowerBound), range.upperBound)
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(Theme.ui(12)).foregroundColor(Theme.inkDim)
                Spacer()
                Text(readout)
                    .font(Theme.mono(11, value == neutral ? .regular : .semibold))
                    .foregroundColor(value == neutral ? Theme.inkFaint : Theme.glow)
                    .animation(Motion.gated(Motion.quick, reduceMotion), value: resetTick)
            }
            VStack(spacing: 3) {
                // `onEditingChanged` brackets the DRAG — true when the thumb is grabbed, false
                // when it is let go. The overlay-suppression flag was being driven from the value
                // setter and `onChange` instead, which meant it went true, then false, and only
                // THEN was a render built: never true when it was read, so the feature was dead on
                // arrival. A gesture's begin and end are the only honest place to bracket a
                // gesture.
                // STEPPED IN THE BINDING, NOT IN THE SLIDER. This is the edit-panel stutter, and it
                // was never Kelvin's own code: `Slider(value:in:step:)` becomes an `NSSlider` with
                // ONE TICK MARK PER STEP — 701 of them for Temp (2500…9500 by 10), 301 for
                // Straighten, 201 for Exposure. Laying one out runs
                // `_rebuildTickMarkRectCache` → `rectOfTickMarkAtIndex:` → `_visualProvider` →
                // `setUsesModernStyle:` → `_rebuildTickMarkRectCache`, re-entering itself per tick,
                // thousands of frames deep. A 600-step automated drag on a 61 MB ARW spent 83% of
                // the main thread inside that recursion and took 349 s instead of 10.
                //
                // Snapping in the binding keeps the behaviour — values still land on the step, and
                // a sub-step drag now produces no change and therefore no render — while the
                // control AppKit builds has no tick marks to lay out.
                Slider(value: steppedValue, in: range, onEditingChanged: onDragging)
                    // The accent stays the same on every slider: it is the language of "where the
                    // value is", and the rail below is the language of "what this does". Making
                    // both vary at once would leave neither reliable.
                    .tint(Theme.glow)
                    .controlSize(.small)
                    // NAMED FOR VOICEOVER. The visible label is a separate `Text` above the
                    // control, so VoiceOver met some fifty panel sliders called "slider" with a bare
                    // number — the whole edit panel was unusable without sight. The label is the
                    // row's name; the value is the same readout the eye gets, units and sign included.
                    .accessibilityLabel(label)
                    .accessibilityValue(value == neutral ? "\(readout), unchanged" : readout)
                    // Live: re-render on every value change during the drag, not just on release.
                    .onChange(of: value) { onChange() }
                ToneRail(identity: identity)
            }
        }
        // Double-click the row to reset this control to its neutral value.
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            // Reset to this control's OWN neutral, not to literal zero. Guarding on
            // `range.contains(0)` made the gesture silently dead on every slider whose scale does
            // not straddle zero — Temp (2500…9500), radial Size, Brush size, Skin tolerance and
            // the three 0.01…0.5 Range sliders. Seven controls where double-click did nothing and
            // nothing said why.
            value = neutral
            onChange()
            resetTick += 1
        }
    }

    private var readout: String {
        // Signed only on a scale that goes below zero, where "+" says which side of neutral the
        // value sits. On Temp (2500…9500), Size or Range it says nothing — "+7846 K" is not a
        // shift of 7846 kelvin — so those read as the plain value they are.
        let sign = value > 0 && range.lowerBound < 0 ? "+" : ""
        return step < 1
            ? String(format: "%@%.2f%@", sign, value, unit)
            : String(format: "%@%.0f%@", sign, value, unit)
    }
}
