# The Mac app

This directory holds Kelvin's Mac app: the SwiftUI editor (`Sources/KelvinApp`, built as
`kelvin-app`) and its tests (`Tests/KelvinAppTests`). Nothing else.

**The name is historical.** Until 0.9 this package also held an on-device vision-language model,
run through MLX, that read each photograph. D27 replaced it with Apple's Vision framework, and D35
deleted the provider and its `kelvin-perceive` tool. No MLX, no model and no weights live here or
anywhere else in the repository. The directory and the SwiftPM package keep the old name because a
couple of dozen scripts, workflows and docs reach them by path; see `docs/DECISIONS.md` D35.

It is still a separate nested package on purpose. The root `Kelvin` package has no external
dependencies and no UI, so its renderer and eval harness stay headless, fast and independently
testable (`docs/ARCHITECTURE.md`). This package depends on the root by path and adds SwiftUI and
Sparkle, the auto-updater, pinned to an exact version.

## Build and test

```sh
cd Integrations/KelvinPerceptionMLX
swift build
swift test
```

From the repository root, `make app` launches the editor and `make open PHOTO=<file>` opens it on
one photograph. `scripts/package-app.sh` assembles the signed bundle; see `docs/RELEASING.md`.
