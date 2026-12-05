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

// MARK: - Keyboard Shortcuts Sheet

struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss

    // Grouped, because this list stopped being scannable at about eight rows. The headings are the
    // same ones the panel uses, so the sheet reads in the order the work happens.
    private let shortcuts: [(key: String, description: String)] = [
        ("— CULLING —", ""),
        ("P  or  Z", "Flag as Keep & advance"),
        ("X", "Flag as Reject & advance"),
        ("U", "Clear this photo's flag"),
        ("← / →", "Previous / next photo"),
        ("— CHOOSING FRAMES —", ""),
        ("⌘-click", "Add or remove one frame from the selection"),
        ("⇧-click", "Extend the selection to this frame"),
        ("⌘A / ⇧⌘A", "Select every frame / clear the selection"),
        ("— LOOKING —", ""),
        ("1 – 4", "Select candidate 1, 2, 3 or 4"),
        ("\\", "Toggle the original (or hold 'Hold to compare')"),
        ("Space", "Zoom to the last ratio, or back to fit"),
        ("⌘= / ⌘−", "Zoom in / out"),
        ("/", "Show or hide the filmstrip"),
        ("— MASKS —", ""),
        ("B / L / R", "Add a brush, linear or radial mask"),
        ("⇧C / ⇧I", "Add a colour-range or luminance mask"),
        ("O", "Show or hide the red mask overlay"),
        ("⌘I", "Invert the selected mask"),
        ("[ / ]", "Brush size down / up"),
        ("⇧[ / ⇧]", "Feather the selected mask in / out"),
        ("— REPAIR —", ""),
        ("H", "Heal tool on / off"),
        ("[ / ]", "Heal size down / up (while healing)"),
        ("⌥-click", "Remove the patch under the pointer"),
        ("— EDITING —", ""),
        ("⌘Z / ⌘⇧Z", "Undo / redo"),
        ("⌘R", "Reset every slider to the candidate"),
        ("— FILES —", ""),
        ("⇧E", "Export this photo"),
        ("⌘O", "Open another photo or folder"),
        ("⌘/", "Show this list")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("KEYBOARD SHORTCUTS")
                    .font(Theme.mono(11, .semibold)).tracking(1.4).foregroundColor(Theme.ink)
                Spacer()
                Button("Done") { dismiss() }
                    .font(Theme.ui(12, .semibold)).foregroundColor(Theme.glow)
                    .buttonStyle(.plain)
            }
            Divider().overlay(Theme.hairline)

            VStack(spacing: 9) {
                ForEach(shortcuts, id: \.key) { item in
                    if item.description.isEmpty {
                        Text(item.key.replacingOccurrences(of: "—", with: "").trimmingCharacters(in: .whitespaces))
                            .font(Theme.mono(9, .semibold)).tracking(1.2)
                            .foregroundColor(Theme.inkFaint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    } else {
                    HStack(spacing: 12) {
                        Text(item.key)
                            .font(Theme.mono(10, .semibold))
                            .foregroundColor(Theme.base)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Theme.glow))
                            .frame(width: 76, alignment: .leading)
                        Text(item.description)
                            .font(Theme.ui(12)).foregroundColor(Theme.ink)
                        Spacer()
                    }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(Theme.surface)
    }
}
