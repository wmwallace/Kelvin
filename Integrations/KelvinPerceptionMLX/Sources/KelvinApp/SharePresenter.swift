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

/// Presents the system share sheet anchored to the Share button, and holds the picker while its
/// menu is up — `NSSharingServicePicker` is not retained by the menu it shows, so a local would
/// deallocate under the open menu. The previous picker is released when the next share replaces
/// it, which is as precise as it needs to be for one small object.
@MainActor
final class SharePresenter: NSObject, NSSharingServicePickerDelegate {
    /// The AppKit view under the SwiftUI button, planted by `ShareAnchor`.
    weak var anchor: NSView?
    private var picker: NSSharingServicePicker?
    /// Runs when the user actually PICKS a service — not when the menu opens, and not when it is
    /// dismissed. The pick log rides on this: a share menu cancelled with Escape is not "this is
    /// the one I wanted", and recording at file-ready time was logging preference signals for
    /// shares that never happened.
    var onDidChoose: (() -> Void)?

    func present(_ items: [Any]) {
        guard let anchor, anchor.window != nil else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = self
        self.picker = picker
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    // Delegate calls arrive on the main thread; the protocol requirement is nonisolated, so this
    // is the save-panel shape again: `assumeIsolated`, true by construction.
    nonisolated func sharingServicePicker(_ picker: NSSharingServicePicker,
                                          didChoose service: NSSharingService?) {
        guard service != nil else { return }   // nil is the menu being dismissed
        MainActor.assumeIsolated { onDidChoose?() }
    }
}

/// A zero-size AppKit view laid under the Share button, existing only because the share picker
/// anchors to a real `NSView` and SwiftUI offers no other route to one.
struct ShareAnchor: NSViewRepresentable {
    let presenter: SharePresenter
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        presenter.anchor = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        presenter.anchor = nsView
    }
}
