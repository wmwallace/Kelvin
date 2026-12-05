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

// MARK: - Design system: "an instrument for light"
//
// Kelvin is the unit of colour temperature — the blackbody scale from warm amber (~2700K)
// through daylight white to cool blue (~9000K). The whole identity derives from that scale,
// which is also real data (every recipe carries a temperature). Dark "darkroom" base so images
// are judged against neutral surrounds; monospaced readouts for the measured numbers; the
// signature is the temperature rail marking each look's white balance on the Kelvin scale.

enum Theme {
    static let base     = Color(hex: 0x121418)   // darkroom, cool near-black
    static let surface  = Color(hex: 0x1A1D23)
    static let surface2 = Color(hex: 0x232830)
    static let hairline = Color(hex: 0x30363F)
    static let ink      = Color(hex: 0xEDEFF3)
    static let inkDim   = Color(hex: 0x8B93A0)
    static let inkFaint = Color(hex: 0x565E6A)
    static let warm     = Color(hex: 0xFF9A55)   // ~2700K
    static let neutral  = Color(hex: 0xF1EADC)   // ~5500K
    static let cool     = Color(hex: 0x6FACFF)   // ~9000K
    static let glow     = Color(hex: 0xFF9A55)   // primary accent
    /// "Look at this" — deliberately NOT the accent colour, and not red. A soft-focus flag is a
    /// question for the photographer, not an error and not a recommendation.
    static let warn     = Color(hex: 0xE8C468)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    // MARK: - Glass
    //
    // **The one rule: glass never touches the photograph.**
    //
    // Translucency is a colour cast. A material behind the canvas would pull whatever is underneath
    // it — the desktop, another window, the Dock — through the surround the eye uses as its
    // reference while judging a grade, and it would do it differently depending on what was open
    // behind Kelvin. So the canvas and its immediate surround stay flatly opaque, forever, and the
    // glass goes on the chrome that floats away from the image: the header, the panel, the footer.
    // That is not a compromise on the look; it is the difference between a darkroom and a lightbox.
    //
    // Real `Material` rather than a translucent fill, because the ask was an app that looks like
    // Apple built it and this is the actual mechanism — backdrop blur plus vibrancy, matched to the
    // system, adapting to what is behind the window.

    /// The floating-chrome material. Behind the panel and the header.
    static let glassSurface: Material = .regularMaterial
    /// Lighter, for cards sitting ON the panel — a second level of the same idea.
    static let glassCard: Material = .ultraThinMaterial

    /// **The signature.** A hairline lit along the blackbody curve — warm at one end, daylight
    /// through the middle, cool at the other — on the top edge of a floating surface.
    ///
    /// This is Kelvin's own physics used as an edge light rather than as a decoration: the same
    /// 2700K → 5500K → 9000K ramp that the temperature rail is built from, the app is named after,
    /// and the icon draws. A glass panel in any other app has a plain white rim; this one catches
    /// light the colour of the thing the product measures.
    ///
    /// Kept to a single hairline and to top edges only. It is the one loud gesture in the pass, and
    /// it earns that by being one pixel tall.
    static let rimLight = LinearGradient(
        colors: [warm.opacity(0.55), neutral.opacity(0.32), cool.opacity(0.5)],
        startPoint: .leading, endPoint: .trailing)

    /// A softer version for card edges, where a full-strength rim on every box would become noise.
    static let rimLightSoft = LinearGradient(
        colors: [warm.opacity(0.22), neutral.opacity(0.13), cool.opacity(0.2)],
        startPoint: .leading, endPoint: .trailing)
}

/// A floating chrome surface: material, a hairline rim lit along the colour-temperature curve, and
/// nothing else.
///
/// A `ViewModifier` rather than a copied stack of modifiers, so "what a floating surface looks like"
/// has one definition and the rim cannot drift out of agreement with itself across four call sites.
struct GlassSurface: ViewModifier {
    var material: Material = Theme.glassSurface
    var cornerRadius: CGFloat = 0
    var rim: LinearGradient = Theme.rimLight
    /// Where the rim sits. A panel is lit along its top; a footer sits below the photograph and is
    /// lit along the edge that faces it.
    var edge: VerticalAlignment = .top

    func body(content: Content) -> some View {
        content
            .background(material)
            .overlay(alignment: edge == .top ? .top : .bottom) {
                Rectangle().fill(rim).frame(height: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

extension View {
    func glassSurface(material: Material = Theme.glassSurface,
                      cornerRadius: CGFloat = 0,
                      rim: LinearGradient = Theme.rimLight,
                      edge: VerticalAlignment = .top) -> some View {
        modifier(GlassSurface(material: material, cornerRadius: cornerRadius, rim: rim, edge: edge))
    }
}

/// Motion in a darkroom: enough to say that something changed, never enough to look at.
///
/// Two durations and one curve, so nothing in the app can ease differently from anything else,
/// and so no amount of later editing can turn this into a place where things bounce. Ease-out
/// only — a movement that decelerates into place reads as the UI settling, where anything that
/// overshoots reads as the UI performing.
///
/// Everything goes through `gated`. Reduce Motion is a photographer asking for stillness, and
/// `nil` is what both `withAnimation` and `.animation(_:value:)` take to mean "make the change
/// now, without moving".
enum Motion {
    static let quick    = Animation.easeOut(duration: 0.14)
    static let standard = Animation.easeOut(duration: 0.20)

    static func gated(_ animation: Animation, _ reduced: Bool) -> Animation? {
        reduced ? nil : animation
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

/// The Kelvin scale: temperature → the colour a blackbody glows at, used for the rail and the
/// per-candidate white-balance dot. Amber (warm/low K) → daylight → blue (cool/high K).
enum KelvinScale {
    static let minK = 2000.0, maxK = 10000.0
    private static let warm:    (Double, Double, Double) = (255, 154, 85)
    private static let neutral: (Double, Double, Double) = (241, 234, 220)
    private static let cool:    (Double, Double, Double) = (111, 172, 255)

    static func position(_ k: Double) -> Double {
        (min(max(k, minK), maxK) - minK) / (maxK - minK)
    }

    static func color(_ k: Double) -> Color {
        let t = min(max(k, minK), maxK)
        let (a, b, f): ((Double, Double, Double), (Double, Double, Double), Double)
        if t <= 5500 { a = warm; b = neutral; f = (t - minK) / (5500 - minK) }
        else { a = neutral; b = cool; f = (t - 5500) / (maxK - 5500) }
        return Color(.sRGB,
                     red: (a.0 + (b.0 - a.0) * f) / 255,
                     green: (a.1 + (b.1 - a.1) * f) / 255,
                     blue: (a.2 + (b.2 - a.2) * f) / 255)
    }

    /// A temperature as the app writes it, everywhere it writes one: rounded, and without a
    /// thousands separator. The Temp slider rounded (`%.0f`) while the footer and the candidate
    /// rows truncated (`Int(_:)`) and grouped, so a fixed cast of 7845.6 K read "7846 K" on the
    /// slider and "7,845 K" under the photograph — two answers to one question, a hand's width
    /// apart. Every readout goes through here so they cannot drift again.
    static func readout(_ k: Double) -> String { String(format: "%.0f", k) }

    static let gradient = LinearGradient(
        colors: [color(2700), color(4200), color(5500), color(7000), color(9000)],
        startPoint: .leading, endPoint: .trailing)
}
