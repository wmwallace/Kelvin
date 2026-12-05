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

/// What a finished render produces, and the only thing a render wakes.
@Observable
@MainActor
final class PreviewState {
    /// The rendered proxy, tagged with the photograph it belongs to so a frame that lands after a
    /// photo switch is ignored rather than shown under the new one's name.
    var active: AppState.TaggedPreview?
    /// The same pixels as a CIImage, for the histogram and the craft self-check. Materialised from
    /// the CGImage rather than left as a filter graph — see the render site.
    var lastRenderedCI: CIImage?
    /// The histogram of `lastRenderedCI`, computed on the render lane with it. See `RenderOutput`.
    var histogram: HistogramView.Reading?
}

/// The photograph on the canvas. Its own view so that a new render redraws the image without
/// re-evaluating the panel beside it.
struct PreviewImage: View {
    @Bindable var preview: PreviewState
    let url: URL?
    let showingOriginal: Bool
    let originalImage: NSImage?
    let zoom: Double
    let pan: CGSize
    /// The photograph in words, for VoiceOver. Passed in rather than reached for: this view has no
    /// `AppState`, and it should not grow one to say a sentence.
    var spoken: String = "The photograph being edited"

    var body: some View {
        let live = preview.active.flatMap { $0.url == url ? $0.image : nil }
        if let img = showingOriginal ? originalImage : (live ?? originalImage) {
            // DRAWN INTO A CANVAS, NOT LAID OUT AS AN IMAGE. `Image(nsImage:).resizable().scaledToFit()`
            // is the obvious spelling, and it is what this was — but a new `NSImage` arrives on every
            // tick of a slider drag, and every new image view value invalidated its layout, which
            // invalidated every flexible stack above it, which re-measured the whole window: 37% of
            // main-thread time in a profile of the drag was `sizeThatFits` and nothing else. A
            // `Canvas` takes whatever size it is offered and has no intrinsic size to re-ask about,
            // so swapping the pixels inside it costs a draw and no layout. The fit is the same
            // arithmetic `scaledToFit` does, with the 24 pt padding applied as an inset. (A CALayer
            // with the CGImage as `contents` was tried next and measured no better — the remaining
            // cost is Core Animation's own commit, which every spelling pays.)
            Canvas { ctx, size in
                let natural = img.size
                guard natural.width > 0, natural.height > 0 else { return }
                let available = CGSize(width: max(0, size.width - 48), height: max(0, size.height - 48))
                let scale = min(available.width / natural.width, available.height / natural.height)
                let w = natural.width * scale, h = natural.height * scale
                ctx.draw(Image(nsImage: img),
                         in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The photograph itself. Announced as what the model read rather than as "image",
                // and marked `.updatesFrequently` so VoiceOver does not re-read the whole label on
                // every tick of a slider drag.
                .accessibilityLabel(spoken)
                .accessibilityAddTraits(.updatesFrequently)
                .scaleEffect(zoom, anchor: .center)
                .offset(pan)
                // Identity is the PHOTOGRAPH, not the rendered image. The image is replaced on
                // every slider move, so keying the transition on it would crossfade the live edit
                // and destroy the one thing this preview exists for.
                .id(url)
                .transition(.opacity)
        }
    }
}

/// What the canvas shows while a photograph has not been drawn yet.
///
/// A LOADING STATE, not a blank canvas and not the previous photograph. The previews are tagged
/// with the photo they belong to, so once the open moves on there is nothing to draw until the new
/// frame decodes — and an empty rectangle for a second or two reads as the app having dropped
/// something. Showing the OLD photo instead would be worse: it is the wrong picture under the new
/// one's name, which is how somebody ends up editing a frame they are not looking at. So: say what
/// is happening. The status line carries the detail; this is the acknowledgement that the click
/// landed.
/// The first open of a session, before anything has decoded: which photo, and what it is waiting on.
struct FirstOpenState: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
                .tint(Theme.glow)
            if let url = appState.imageURL {
                Text(url.lastPathComponent)
                    .font(Theme.mono(12))
                    .foregroundColor(Theme.ink)
            }
            Text(appState.statusMessage)
                .font(Theme.mono(11))
                .foregroundColor(Theme.inkDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct CanvasLoadingState: View {
    @Bindable var preview: PreviewState
    let url: URL?
    let hasOriginal: Bool
    let isProcessing: Bool
    let status: String

    var body: some View {
        let live = preview.active.flatMap { $0.url == url ? $0.image : nil }
        if live == nil, !hasOriginal, isProcessing {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                    .tint(Theme.glow)
                Text(status)
                    .font(Theme.mono(11))
                    .foregroundColor(Theme.inkDim)
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The histogram, likewise: it reads the rendered pixels, so it belongs to the render rather than
/// to the panel it is drawn at the top of.
struct HistogramHost: View {
    @Bindable var preview: PreviewState
    var body: some View { HistogramView(reading: preview.histogram) }
}

// MARK: - Signature: the temperature rail

struct TemperatureRail: View {
    /// Marks along the scale, coloured by their Kelvin. nil temperatures (as-shot) are omitted.
    let marks: [(k: Double, emphasized: Bool)]
    var showTicks = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(KelvinScale.gradient)
                    .frame(height: 3)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .opacity(0.55)
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    let x = CGFloat(KelvinScale.position(mark.k)) * geo.size.width
                    Circle()
                        .fill(KelvinScale.color(mark.k))
                        .frame(width: mark.emphasized ? 11 : 6, height: mark.emphasized ? 11 : 6)
                        .overlay(Circle().stroke(Theme.base, lineWidth: mark.emphasized ? 2.5 : 1.5))
                        .shadow(color: mark.emphasized ? KelvinScale.color(mark.k).opacity(0.6) : .clear, radius: 5)
                        .position(x: min(max(x, 6), geo.size.width - 6), y: geo.size.height / 2)
                }
            }
        }
        .frame(height: 14)
    }
}
