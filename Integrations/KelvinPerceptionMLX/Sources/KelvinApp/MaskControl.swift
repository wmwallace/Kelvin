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

// MARK: - Mask control (toggle + strength for an auto-mask)

struct MaskControl: View {
    let name: String
    @Binding var isOn: Bool
    @Binding var strength: Double
    let onChange: () -> Void
    /// The full local adjustment set for this mask. Optional so the control still works for
    /// callers that only want the toggle.
    var maskId: String? = nil
    var adjustment: ((String) -> Binding<Double>)? = nil
    var feather: Binding<Double>? = nil
    var tightness: Binding<Double>? = nil
    var invert: Binding<Bool>? = nil
    var onReset: (() -> Void)? = nil
    /// Whether this mask is the one the overlay is showing, and how to say "show me this one".
    /// Clicking a selected mask again clears the selection, which is what puts the red away.
    var isSelected: Bool = false
    var onSelect: () -> Void = {}
    /// Bracket a tone drag so the overlay can step aside while the picture is being judged.
    var onAdjustBegin: () -> Void = {}
    var onAdjustEnd: () -> Void = {}
    /// Folded by default. A subject mask usually needs nothing beyond the strength Kelvin chose,
    /// and six sliders per mask unfolded would rebuild the wall of controls the sidebar just lost.
    @State private var showAdjustments = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle(isOn: $isOn) {
                    Text(name).font(Theme.ui(13, .medium)).foregroundColor(Theme.ink)
                }
                .toggleStyle(.switch).tint(Theme.glow)
                .onChange(of: isOn) { onChange() }
                Spacer()
                // Show-me-this-one, and click again to put it away. The auto masks previously had
                // no way to say either: the overlay picked one on its own and the panel offered
                // nothing to change or clear that choice.
                Button(action: onSelect) {
                    Image(systemName: isSelected ? "eye.fill" : "eye")
                        .font(.system(size: 10))
                        .foregroundColor(isSelected ? Theme.glow : Theme.inkFaint)
                }
                .buttonStyle(.plain)
                .help(isSelected ? "Hide this mask's overlay" : "Show where this mask falls")
                .accessibilityLabel(isSelected ? "Hide overlay" : "Show overlay")
            }

            if isOn {
                HStack {
                    Text("Strength").font(Theme.ui(11)).foregroundColor(Theme.inkDim)
                    Spacer()
                    Text("\(Int(strength))%").font(Theme.mono(10)).foregroundColor(Theme.glow)
                }
                // Live, like every `ToneSlider`. Commit-on-release here alone made the one control
                // in the panel that does not preview read as a control that does not work.
                // Snapped in the binding, not with `step:` — the NSSlider tick-mark recursion that
                // `ToneSlider` documents (83% of the main thread on a 600-step drag) is built by
                // ANY stepped Slider, and this one had 101 ticks per auto mask.
                Slider(value: Binding(get: { strength }, set: { strength = $0.rounded() }), in: 0...100)
                    .onChange(of: strength) { onChange() }
                    .tint(Theme.glow).controlSize(.small)

                if let adjustment {
                    Button {
                        withAnimation(Motion.gated(Motion.quick, reduceMotion)) { showAdjustments.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 7, weight: .bold))
                                .rotationEffect(.degrees(showAdjustments ? 90 : 0))
                            Text("Adjust").font(Theme.mono(9, .semibold)).tracking(1)
                            Spacer()
                            if onReset != nil && showAdjustments {
                                Button("Reset") { onReset?() }
                                    .buttonStyle(.plain)
                                    .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                            }
                        }
                        .foregroundColor(Theme.inkDim)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAdjustments {
                        VStack(spacing: 10) {
                            ForEach(AppState.maskAdjustmentSpecs, id: \.key) { spec in
                                ToneSlider(label: spec.label,
                                           value: adjustment(spec.key),
                                           range: spec.range,
                                           step: spec.key == "exposure_ev" ? 0.05 : 1,
                                           unit: spec.unit,
                                           onChange: onChange,
                                           identity: ToneIdentity.adjustment(spec.key),
                                           onDragging: { $0 ? onAdjustBegin() : onAdjustEnd() })
                            }
                            if let feather {
                                ToneSlider(label: "Feather", value: feather, range: 0...100,
                                           step: 1, unit: "", onChange: onChange)
                            }
                            if let tightness {
                                ToneSlider(label: "Tightness", value: tightness, range: 0...100,
                                           step: 1, unit: "", onChange: onChange)
                            }
                            if let invert {
                                Toggle(isOn: invert) {
                                    Text("Invert — adjust everything else")
                                        .font(Theme.ui(11)).foregroundColor(Theme.inkDim)
                                }
                                .toggleStyle(.switch).tint(Theme.glow)
                                .onChange(of: invert.wrappedValue) { onChange() }
                            }
                        }
                        .padding(.top, 2)
                        .transition(.opacity)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Theme.surface.opacity(0.5))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Theme.glow.opacity(0.6) : Theme.hairline.opacity(0.6),
                            lineWidth: isSelected ? 1.5 : 1))
        )
    }
}
