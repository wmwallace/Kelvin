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

struct CandidateRow: View {
    let candidate: CandidateViewModel
    let isSelected: Bool
    let onSelect: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var temp: Double? { candidate.baseRecipe.global.temperatureK }

    /// What makes THIS candidate different from the others, in at most three numbers.
    ///
    /// The row used to show exposure and nothing else, which made four genuinely different options
    /// describe themselves identically: `RecipeEngine.exposure` deliberately returns exactly zero for
    /// any frame whose median luma sits between 0.30 and 0.60 — "leave a reasonably-exposed frame
    /// alone" — and that band covers most competently exposed photographs. So the picker was
    /// reporting the one value designed not to move, while the contrast and vibrance that actually
    /// separate Natural from Dramatic went unmentioned.
    ///
    /// Ordered by how much a photographer would notice, not by magnitude: exposure first when it is
    /// doing anything, then contrast, then colour. Empty means this candidate really is a no-op,
    /// which is worth saying out loud rather than dressing up as "+0.00 EV".
    private var signature: String {
        let g = candidate.baseRecipe.global
        var parts: [String] = []
        if abs(g.exposureEV) >= 0.01 { parts.append(String(format: "%+.2f EV", g.exposureEV)) }
        if abs(g.contrast) >= 1 { parts.append(String(format: "%+.0f contrast", g.contrast)) }
        if abs(g.vibrance) >= 1 { parts.append(String(format: "%+.0f vibrance", g.vibrance)) }
        else if abs(g.saturation) >= 1 { parts.append(String(format: "%+.0f saturation", g.saturation)) }
        if parts.isEmpty, abs(g.highlights) >= 1 {
            parts.append(String(format: "%+.0f highlights", g.highlights))
        }
        return parts.isEmpty ? "as shot" : parts.prefix(3).joined(separator: " · ")
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(nsImage: candidate.previewImage)
                    .resizable().scaledToFill()
                    .frame(width: 62, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1))

                // THE MIDDLE COLUMN IS THE ONE THAT GIVES. A row is a 62 pt thumbnail, a name, a
                // line of numbers and a temperature — and in a 300 pt panel there is not room for
                // all of it at natural width. Without saying which part yields, SwiftUI shared the
                // shortfall out and pushed the temperature off the edge, so the panel looked cut in
                // half. The name and the numbers truncate; the temperature does not, because a
                // half-drawn "as-shot" is worse than a shortened signature.
                VStack(alignment: .leading, spacing: 5) {
                    Text(candidate.label)
                        .font(Theme.ui(14, .semibold))
                        .foregroundColor(isSelected ? Theme.ink : Theme.inkDim)
                        .lineLimit(1)
                    // WORDS FIRST, NUMBERS ON HOVER. "Softer contrast, quieter colour" is what the
                    // look does to this photograph; "−16 contrast · −5 vibrance" is how, and it is
                    // the professional's affordance rather than this app's (CLAUDE.md, the audience).
                    Text(candidate.summary.isEmpty ? signature : candidate.summary)
                        .font(Theme.ui(11)).foregroundColor(Theme.inkFaint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(signature)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 5) {
                    Circle().fill(temp.map(KelvinScale.color) ?? Theme.inkFaint)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
                    Text(temp.map { "\(KelvinScale.readout($0))K" } ?? "as-shot")
                        .font(Theme.mono(9)).foregroundColor(Theme.inkFaint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .layoutPriority(1)
            }
            .padding(9)
            // The candidate rows are the one piece of content in the panel worth making of glass:
            // they are cards ABOUT photographs, sitting on chrome, and they are what the eye goes to
            // first. The selected one takes the rim light — the same warm-through-cool hairline the
            // header and footer carry — so "chosen" is said in the app's own physics rather than
            // with a second accent colour.
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.glassCard)
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .fill(isSelected ? Theme.glow.opacity(0.10) : Color.clear))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isSelected
                                          ? AnyShapeStyle(Theme.rimLight)
                                          : AnyShapeStyle(Theme.hairline.opacity(0.5)),
                                          lineWidth: isSelected ? 1.5 : 1))
            }
        }
        .buttonStyle(.plain)
        // The row is a thumbnail plus two lines of numbers, so unlabelled it announces as an image
        // and a shrug. Spoken, it is the style, then what actually separates it from the others.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(candidate.summary.isEmpty
                            ? (signature.isEmpty ? "\(candidate.label), no adjustments"
                                                 : "\(candidate.label), \(signature)")
                            : "\(candidate.label), \(candidate.summary)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        // `children: .ignore` REPLACES the button's element with a new one, and on macOS the new one
        // inherits the label and the traits but not the press. VoiceOver's VO-Space reported success
        // and chose nothing — on the one control the app exists for — while every plain Button in the
        // panel worked. The action has to be handed back explicitly.
        .accessibilityAction { onSelect() }
        // Picking a candidate is the one act this whole app is built around, and the selection
        // moves between rows — so the border and fill hand over rather than cutting. Colour and
        // stroke width only: no scale, no shadow, nothing that would make a row jump at the eye
        // while it is being compared against the photograph.
        .animation(Motion.gated(Motion.quick, reduceMotion), value: isSelected)
    }
}
