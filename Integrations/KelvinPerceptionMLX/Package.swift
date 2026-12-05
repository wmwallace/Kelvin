// swift-tools-version:6.1
import PackageDescription

// The Mac app. This package holds `KelvinApp` (the SwiftUI editor, product `kelvin-app`) and its
// tests, and nothing else.
//
// The directory and package name are historical. Until D27 this package also held the MLX
// vision-language-model provider, which is why it was split from the root in the first place: MLX
// pulled a large dependency graph and compiled Metal kernels, and the root package's renderer and
// eval harness had to stay headless and fast. The app has read scenes with Apple's Vision framework
// since D27, and D35 deleted the MLX provider and `kelvin-perceive` outright. The name stays
// because a couple of dozen scripts, workflows and docs reach this directory by path.
//
// The split itself still earns its place: the root package has no external dependencies and no
// UI; this one carries SwiftUI and Sparkle.
//
// Build it explicitly:  cd Integrations/KelvinPerceptionMLX && swift build
let package = Package(
    name: "KelvinPerceptionMLX",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        // The SwiftUI app. It lives here (not the root package) so the root stays free of UI and
        // of external dependencies.
        .executable(name: "kelvin-app", targets: ["KelvinApp"])
    ],
    dependencies: [
        .package(name: "Kelvin", path: "../.."),
        // Auto-update for the released .app. MIT-licensed, GPL-compatible. The updater only
        // activates inside a bundle whose Info.plist carries SUFeedURL (see AppMain) — a
        // `swift run` dev build has no plist and therefore no update machinery at all.
        // Pinned exact: applications pin, and the version in use is the one the release process
        // has actually been exercised against. Bump deliberately.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.8.1")
    ],
    targets: [
        .executableTarget(
            name: "KelvinApp",
            dependencies: [
                // The app reads scenes with Apple's Vision framework (D27), which is part of
                // macOS: no model is linked, no weights are carried.
                .product(name: "KelvinCore", package: "Kelvin"),
                .product(name: "Sparkle", package: "Sparkle")
            ]
            // Icon comes from the packaged .app's .icns (CFBundleIconFile) — no runtime
            // Bundle.module lookup, which fatal-errors inside a hand-assembled bundle.
        ),
        // The app layer's logic, tested. It had no test target at all, and a whole class of bug
        // shipped straight through the gap: two mask editors offering different adjustment lists,
        // `toMask()` dropping adjustments the renderer honours, sidecar fields silently not
        // persisted. All of those are pure value-level rules with no window in sight.
        //
        // Depending on an EXECUTABLE target is deliberate and it does work: SwiftPM links the test
        // bundle against the executable's objects and hides `_main`, so `@testable import KelvinApp`
        // reaches the whole app module without KelvinApp having to be split into a library first.
        // Views are out of scope here — nothing in this target renders SwiftUI.
        .testTarget(
            name: "KelvinAppTests",
            dependencies: [
                "KelvinApp",
                .product(name: "KelvinCore", package: "Kelvin")
            ],
            // The test bundle links KelvinApp, which links @rpath/Sparkle.framework — and the
            // build system copies that framework next to the .xctest, not inside it. Three
            // levels up from Contents/MacOS/KelvinAppTests is the products directory where it
            // lives; without this, every test dies in dlopen before one assertion runs.
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])
            ]
        )
    ]
)
