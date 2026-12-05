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

// MARK: - Root

struct ContentView: View {
    /// Owned by `KelvinApp` rather than created here, so the File menu can drive the same state
    /// the window shows — a menu command with no route to the app's state is a dead menu.
    @Bindable var appState: AppState
    @State private var isTargeted = false
    @State private var panStart = CGSize.zero
    /// How tall the preview column is, so the filmstrip can be told what it may take.
    @State private var paneHeight: Double = 600
    @State private var zoomStart = 1.0
    /// A class in `@State` on purpose: the picker and the anchor view must keep their identity
    /// across body re-evaluations, and nothing observes them — nothing on screen changes when
    /// they do.
    @State private var sharePresenter = SharePresenter()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // `KELVIN_PRINT_CHANGES=1` prints which dependency re-evaluated this body, per evaluation.
        // Diagnostics only: this is the root of the window, and a body evaluation here is the
        // expensive kind. See Diagnostics.swift for the rest of the instruments.
        let _ = Diagnostics.noteRootBodyEvaluation()
        let _ = Diagnostics.printChangesEnabled ? Self._printChanges() : ()
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            // As soon as the photo is decoded. Waiting for perception before showing ANYTHING
            // meant dropping a file and watching an empty drop zone for the length of a model
            // run — the photo is right there, so show it and let the looks arrive around it.
            if appState.proxyCI != nil {
                workspace
            } else if appState.isProcessing, appState.imageURL != nil {
                // The first photo of a session, still on its way in. Usually two seconds of
                // "Decoding…"; for a file macOS has evicted to iCloud, the length of a download —
                // a minute and a half, measured — and the welcome screen for all of it read as if
                // the open had been ignored. Its own view, so the status text changing does not
                // re-evaluate this body (D23).
                FirstOpenState(appState: appState)
            } else {
                emptyState
            }
        }
        .background(Theme.base)
        .preferredColorScheme(.dark)
        // The drop target is the WHOLE WINDOW, not just the empty state. It used to live only on
        // the empty state, which meant that once you had a photo open there was no way at all to
        // bring another one in — dragging did nothing, and there was no Open command either. The
        // filmstrip only ever shows the folder you came from, so a second shoot was unreachable.
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            Task { @MainActor in await appState.openDropped(providers) }
            return true
        }
        // A drop hint over the workspace too — without it, dragging onto an open photo gives no
        // sign the window will take it.
        .overlay {
            if isTargeted && appState.proxyCI != nil {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Theme.glow.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [7, 6]))
                    .background(Theme.base.opacity(0.35))
                    .overlay(
                        Text("Drop to open")
                            .font(Theme.ui(15, .semibold))
                            .foregroundColor(Theme.ink)
                    )
                    .padding(18)
                    .allowsHitTesting(false)
            }
        }
        // Culling is keyboard work. Clicking a flag costs a second or two per frame, which across
        // a few hundred frames is most of an hour of pure motion — so the decision and the move to
        // the next photo are one keystroke. Hidden buttons rather than a visible toolbar: they
        // exist to carry the shortcut, not to be clicked.
        .overlay {
            if appState.proxyCI != nil {
                VStack(spacing: 0) {
                // ⌘ combinations are safe while typing — nothing types ⌘R — so they stay installed.
                Group {
                    Button("") { appState.setZoom(appState.zoom * 1.25) }
                        .keyboardShortcut("=", modifiers: .command)
                    Button("") { appState.setZoom(appState.zoom / 1.25) }
                        .keyboardShortcut("-", modifiers: .command)
                    Button("") { appState.resetToCandidate() }
                        .keyboardShortcut("r", modifiers: .command)
                    Button("") { appState.invertSelectedMask() }
                        .keyboardShortcut("i", modifiers: .command)
                }
                // EVERYTHING BELOW IS A LETTER SOMEBODY MIGHT BE TYPING — including the shifted
                // ones, since `⇧C` is how you type a capital C, and the arrow keys, which move a
                // caret before they move to the next photograph.
                if !appState.isEditingText {
                Group {
                    Button("") { appState.flagCurrentAndAdvance(.keep) }
                        .keyboardShortcut("p", modifiers: [])
                    Button("") { appState.flagCurrentAndAdvance(.reject) }
                        .keyboardShortcut("x", modifiers: [])
                    Button("") { appState.showMaskOverlay.toggle(); appState.onEdit() }
                        .keyboardShortcut("o", modifiers: [])
                    // `H` is what Lightroom binds healing to, and SHORTCUTS-PROPOSED listed it as
                    // unadopted only because healing had no tool mode to toggle. It has one now.
                    Button("") { appState.healToolActive.toggle() }
                        .keyboardShortcut("h", modifiers: [])
                    // One pair of keys sizes whichever round tool has the canvas. The heal tool
                    // works at a tenth the brush's scale, so it gets its own step — sharing the
                    // brush's 0.02 would jump a heal from smallest to largest in three presses.
                    Button("") {
                        if appState.healToolActive { appState.adjustHealRadius(by: -0.002) }
                        else { appState.adjustBrushRadius(by: -0.02) }
                    }
                        .keyboardShortcut("[", modifiers: [])
                    Button("") {
                        if appState.healToolActive { appState.adjustHealRadius(by: 0.002) }
                        else { appState.adjustBrushRadius(by: 0.02) }
                    }
                        .keyboardShortcut("]", modifiers: [])
                    Button("") { appState.selectCandidateIndex(0) }
                        .keyboardShortcut("1", modifiers: [])
                    Button("") { appState.selectCandidateIndex(1) }
                        .keyboardShortcut("2", modifiers: [])
                    Button("") { appState.selectCandidateIndex(2) }
                        .keyboardShortcut("3", modifiers: [])
                    Button("") { appState.selectCandidateIndex(3) }
                        .keyboardShortcut("4", modifiers: [])
                    Button("") { Task { await appState.advance(by: 1) } }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                    Button("") { Task { await appState.advance(by: -1) } }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                }
                // A SECOND GROUP because SwiftUI's ViewBuilder takes ten children and no more, and
                // a group that silently drops its eleventh shortcut would be a bug nobody could see.
                Group {
                    // Lightroom's vocabulary where Kelvin has the same action, so hands that already
                    // know one editor do not have to learn this one. Only bound where the action
                    // genuinely exists — see docs/SHORTCUTS-PROPOSED.md for what was left out and
                    // why, including the keys that collide.
                    //
                    // `Z` joins `P` rather than replacing it: `P` is in the shipped shortcuts sheet
                    // and in people's fingers, and taking it away to match a list would be a cost
                    // paid by the only user this app currently has.
                    Button("") { appState.flagCurrentAndAdvance(.keep) }
                        .keyboardShortcut("z", modifiers: [])
                    Button("") { appState.clearFlagOnCurrent() }
                        .keyboardShortcut("u", modifiers: [])
                    // Before/after as a TOGGLE, alongside press-and-hold. Holding is right when you
                    // want a glance; a toggle is right when you want to look properly.
                    Button("") { appState.showingOriginal.toggle() }
                        .keyboardShortcut("\\", modifiers: [])
                    Button("") { appState.toggleFilmstrip() }
                        .keyboardShortcut("/", modifiers: [])
                    // Comparing Kelvin's answers against each other, which is the one act the app
                    // exists for and had no key. `C` is free and is what the word starts with;
                    // `⇧C` is taken and means something else.
                    Button("") { appState.toggleCompare() }
                        .keyboardShortcut("c", modifiers: [])
                    // A view entered with one keystroke has to be leavable with the key everything
                    // else is leavable with.
                    Button("") { appState.closeCompare() }
                        .keyboardShortcut(.escape, modifiers: [])
                    Button("") { appState.toggleZoomRatio() }
                        .keyboardShortcut(.space, modifiers: [])
                    Button("") { openExportPanel() }
                        .keyboardShortcut("e", modifiers: .shift)
                    // Selecting frames in the strip. ⌘A / ⇧⌘A are the system's own pair for this
                    // and mean nothing else here, so borrowing them costs no other shortcut.
                    Button("") { appState.selectAllPhotos() }
                        .keyboardShortcut("a", modifiers: .command)
                    Button("") { appState.clearSelection() }
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                }
                Group {
                    // The mask kit. `M` opens the section rather than drawing anything, because
                    // "masking tool" in the list is a mode and Kelvin's masks are objects you add.
                    Button("") { appState.addUserMask(.brush) }
                        .keyboardShortcut("b", modifiers: [])
                    Button("") { appState.addUserMask(.linear) }
                        .keyboardShortcut("l", modifiers: [])
                    Button("") { appState.addUserMask(.radial) }
                        .keyboardShortcut("r", modifiers: [])
                    Button("") { appState.addUserMask(.colorRange) }
                        .keyboardShortcut("c", modifiers: .shift)
                    Button("") { appState.addUserMask(.luminance) }
                        .keyboardShortcut("i", modifiers: .shift)
                    Button("") { appState.adjustSelectedFeather(by: 4) }
                        .keyboardShortcut("]", modifiers: .shift)
                    Button("") { appState.adjustSelectedFeather(by: -4) }
                        .keyboardShortcut("[", modifiers: .shift)
                }
                }
                }
                .opacity(0).frame(width: 0, height: 0)
            }
        }
        .task { await appState.loadDemoIfRequested() }
        .sheet(isPresented: $showShortcutsSheet) { ShortcutsSheet() }
        .sheet(item: $appState.shootCheck, onDismiss: { appState.cancelShootCheck() }) { model in
            ShootCheckSheet(appState: appState, model: model)
        }
        // The only confirmation in the app, for the only action that touches an original. It names
        // the Trash rather than saying "delete", because where the files go is the reason this is
        // an acceptable thing to offer at all.
        .confirmationDialog(
            appState.trashPrompt,
            isPresented: Binding(get: { !appState.pendingTrash.isEmpty },
                                 set: { if !$0 { appState.pendingTrash = [] } }),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) { appState.confirmTrash() }
            Button("Cancel", role: .cancel) { appState.pendingTrash = [] }
        } message: {
            Text("They go to the Finder's Trash, so you can put them back. Your edits are kept "
                 + "either way — restore a photo and its edit is still there.")
        }
    }

    @State private var showShortcutsSheet = false

    // MARK: Header — wordmark + instrument status readout

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(KelvinScale.gradient)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
                Text(Branding.displayName.uppercased())
                    .font(Theme.ui(15, .semibold))
                    .tracking(4)
                    .foregroundColor(Theme.ink)
                // Which build you are looking at, in the window as well as on the Dock icon — the
                // Dock is no help when the window is full-screen or the icon is hidden behind
                // another. Absent entirely in a release; see BuildIdentity.
                if let badge = BuildIdentity.badge {
                    Text(badge)
                        .font(Theme.mono(9, .semibold))
                        .tracking(1)
                        .foregroundColor(Theme.base)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.warn))
                        .help("A build from source, not the installed app")
                }
            }
            Spacer()
            HStack(spacing: 12) {
                if appState.isProcessing {
                    ProgressView().controlSize(.small).tint(Theme.glow)
                } else {
                    Circle().fill(Theme.glow).frame(width: 5, height: 5)
                }
                Text(appState.statusMessage)
                    .font(Theme.mono(11))
                    .foregroundColor(Theme.inkDim)
                    // Identifiers are for the UI tests (KelvinMacUITests); VoiceOver reads the text.
                    .accessibilityIdentifier("status")
                Button(action: { showShortcutsSheet = true }) {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard").font(.system(size: 10))
                        Text("Shortcuts").font(Theme.mono(10))
                    }
                    .foregroundColor(Theme.inkDim)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().stroke(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                // ⌘/ rather than the "?" the tooltip used to promise: nothing was bound to "?",
                // and it needs Shift on most layouts anyway, so it would not have fired reliably
                // even if it had been. ⌘/ is the macOS convention for this and takes no modifier
                // gymnastics.
                .keyboardShortcut("/", modifiers: .command)
                .help("Keyboard shortcuts (⌘/)")

                // ⌥⌘P, and NOT the bare Tab that Lightroom and Capture One use.
                //
                // Tab was the first choice for exactly the right reason — it is a photographer's
                // muscle memory and the proposed-shortcuts list does not claim it — and it does not
                // work. AppKit takes Tab for keyboard focus traversal before a SwiftUI
                // `keyboardShortcut` ever sees it: tested against a real window, the key moved focus
                // and the panel stayed put. Claiming it in the tooltip while nothing happened would
                // be worse than picking a duller key that fires.
                Button(action: { togglePanel() }) {
                    Image(systemName: panelCollapsed ? "sidebar.right" : "sidebar.trailing")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.inkDim)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(Capsule().stroke(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("p", modifiers: [.command, .option])
                .help(panelCollapsed ? "Show the edit panel (⌥⌘P)" : "Hide the edit panel (⌥⌘P)")
                .accessibilityLabel(panelCollapsed ? "Show the edit panel" : "Hide the edit panel")

                // ⌘, has always worked and the menu item has always been there, but there was no
                // way to DISCOVER either from inside the window — and this app hides its title bar,
                // so the menu is the last place someone looks. Two preferences that change what
                // happens to your files live in there; they should not be a thing you have to
                // already know about.
                // Next to Settings, because the two things someone wants after using an app for ten
                // minutes are to change something and to ask for something. A pre-alpha with no
                // route for the second is one that only hears from people annoyed enough to go
                // looking for the repository.
                Button(action: { NSWorkspace.shared.open(AppInfo.featureRequestURL) }) {
                    Image(systemName: "lightbulb")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.inkDim)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(Capsule().stroke(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Request a feature")
                .accessibilityLabel("Request a feature")

                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.inkDim)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(Capsule().stroke(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
                .accessibilityLabel("Settings")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        // The title bar is hidden, so this strip IS the window's top edge — the first thing the eye
        // lands on and the right place for the material to announce itself.
        .glassSurface(edge: .bottom)

    }

    // MARK: Empty state — the scale is the hero

    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    Text("Read the light.")
                        .font(Theme.ui(40, .medium))
                        .foregroundColor(Theme.ink)
                    Text("Drop a photo — or a whole folder. \(Branding.displayName) reads the scene on-device and offers a few finished looks: pick one, tune it, then apply it across the shoot. Open a single frame and the rest of its folder is listed alongside it, ready when you want it.")
                        .textSelection(.enabled)
                        .font(Theme.ui(14))
                        .foregroundColor(Theme.inkDim)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }

                // The blackbody scale, labelled — the signature, front and centre.
                VStack(spacing: 8) {
                    TemperatureRail(marks: [(2900, false), (5500, false), (8600, false)], showTicks: true)
                        .frame(width: 440)
                    HStack {
                        Text("2900K warm").foregroundColor(KelvinScale.color(2900))
                        Spacer()
                        Text("5500K daylight").foregroundColor(Theme.inkDim)
                        Spacer()
                        Text("8600K cool").foregroundColor(KelvinScale.color(8600))
                    }
                    .font(Theme.mono(10))
                    .frame(width: 440)
                }

                Button(action: appState.chooseAndOpen) {
                    // "or folder", because the panel accepts both and always has. Saying only
                    // "photo" made opening a folder look like something the app was not offering,
                    // and made the shoot appearing in the strip look like a surprise.
                    Text("Choose a photo or folder")
                        .font(Theme.ui(13, .semibold))
                        .foregroundColor(Theme.base)
                        .padding(.horizontal, 22).padding(.vertical, 11)
                        .background(Capsule().fill(Theme.glow))
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Text("RAW · JPEG · HEIC · PNG · TIFF   —   on-device, your photos never leave your Mac")
                .font(Theme.mono(10))
                .foregroundColor(Theme.inkFaint)
                .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 0)
                .fill(isTargeted ? Theme.glow.opacity(0.06) : Color.clear)
        )
        .overlay(alignment: .center) {
            if isTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Theme.glow.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                    .padding(24)
            }
        }
    }

    // MARK: Workspace

    /// Canvas, footer and filmstrip — everything that is not the edit panel.
    ///
    /// Extracted so `workspace` can hand it to an `HSplitView` when the panel is showing and use it
    /// on its own when it is not. **That structure is the fix, not a tidy-up.** The first attempt put
    /// an `if` around the sidebar *inside* the split view, which builds and does nothing:
    /// `HSplitView` is backed by `NSSplitView`, it resolves its panes when it is created, and a pane
    /// that disappears from the `ViewBuilder` afterwards leaves the divider and the space behind.
    /// Reported, correctly, as "panel doesn't collapse".
    private var canvasColumn: some View {
        // Preview + the active look's white balance on the rail
        VStack(spacing: 0) {
                GeometryReader { geo in
                    ZStack {
                        if appState.comparing {
                            // The grid TAKES the canvas rather than floating over it. Kelvin's
                            // answers deserve the same space the photograph gets, and a panel
                            // hovering over a dimmed picture would be comparing two crops of
                            // whatever it did not cover.
                            CandidateCompareView(appState: appState)
                        } else {
                        PreviewImage(preview: appState.preview,
                                     url: appState.imageURL,
                                     showingOriginal: appState.showingOriginal,
                                     originalImage: appState.originalPreviewImage,
                                     zoom: appState.zoom,
                                     pan: appState.pan,
                                     spoken: appState.imageURL.map {
                                         appState.spokenDescription(for: $0)
                                     } ?? "The photograph being edited")
                        // The loading state reads the live preview, so it lives in a view of its own
                        // that observes `preview` — read here, every render tick re-evaluated this
                        // whole canvas, gestures and overlays included (D23's rule, and the reason
                        // `PreviewImage` takes `preview` rather than an image).
                        CanvasLoadingState(preview: appState.preview, url: appState.imageURL,
                                           hasOriginal: appState.originalPreviewImage != nil,
                                           isProcessing: appState.isProcessing,
                                           status: appState.statusMessage)
                        }
                    }
                    // Photos come in from the filmstrip, a drop, or the arrow keys. A hard cut
                    // between two frames of the same shoot reads as a flicker; a short fade makes
                    // it obvious that the frame changed rather than the edit.
                    .animation(Motion.gated(Motion.standard, reduceMotion), value: appState.imageURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay(alignment: .topLeading) {
                        if appState.showingOriginal { beforeBadge }
                        else if appState.paintingMaskId != nil { paintingBadge }
                        else if appState.pickingInstance { pickingBadge }
                        else if appState.seedingMaskId != nil { seedingBadge }
                        else if appState.tappingMaskId != nil { tappingBadge }
                        else if appState.healToolActive { healingBadge }
                    }
                    .contentShape(Rectangle())
                    // One drag does the right thing: paint (brush armed), else pan (zoomed in).
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            // Picking takes the drag but does nothing with it: a click is a drag of
                            // zero distance, and letting the pan branch run would slide the photo
                            // under the pointer between press and release.
                            if appState.pickingInstance || appState.seedingMaskId != nil
                                || appState.tappingMaskId != nil { return }
                            // Same reason as picking: the heal lands on release, so the drag branch
                            // must not pan the photo out from under the pointer first.
                            if appState.healToolActive { return }
                            if appState.paintingMaskId != nil { appState.paintAt(v.location, container: geo.size) }
                            else if appState.zoom > 1.01 {
                                appState.pan = CGSize(width: panStart.width + v.translation.width,
                                                      height: panStart.height + v.translation.height)
                            }
                        }
                        .onEnded { v in
                            // Resolved on RELEASE rather than as an `onTapGesture`, which would
                            // otherwise wait to see whether a second click is coming (the canvas
                            // has a double-click-to-fit) and make selecting feel laggy.
                            if appState.pickingInstance {
                                appState.pickInstance(at: v.location, container: geo.size)
                                return
                            }
                            if appState.seedingMaskId != nil {
                                appState.seedWand(at: v.location, container: geo.size)
                                return
                            }
                            if appState.tappingMaskId != nil {
                                // ⌥ takes a piece off, the heal tool's modifier for the same idea.
                                appState.tapObject(at: v.location, container: geo.size,
                                                   exclude: NSEvent.modifierFlags.contains(.option))
                                return
                            }
                            if appState.healToolActive {
                                // ⌥ removes instead of adding, so a misjudged patch is undone
                                // where you are already looking rather than from the panel.
                                appState.healAt(v.location, container: geo.size,
                                                remove: NSEvent.modifierFlags.contains(.option))
                                return
                            }
                            panStart = appState.pan
                        })
                    // Pinch to zoom (trackpad).
                    .simultaneousGesture(MagnificationGesture()
                        .onChanged { appState.setZoom(zoomStart * $0) }
                        .onEnded { _ in zoomStart = appState.zoom })
                    // Draggable handles for the selected radial / graduated mask.
                    .overlay { maskCanvasOverlay(in: geo.size) }
                    .overlay { subjectHighlightOverlay(in: geo.size) }
                    // This was written but never attached, so the old "circle the spots" toggle
                    // drew nothing at all — the one control that was supposed to prove the repair
                    // had happened. Found by looking at the window instead of the tests.
                    .overlay { repairSpotOverlay(in: geo.size) }
                    // Double-click to fit.
                    .onTapGesture(count: 2) { appState.resetZoom(); zoomStart = 1 }
                    // Escape leaves an armed mode. Best-effort by nature — it needs the canvas to
                    // hold focus — which is why the badge is tappable too.
                    .onExitCommand {
                        if appState.pickingInstance { appState.pickingInstance = false }
                        else if appState.seedingMaskId != nil { appState.seedingMaskId = nil }
                        else if appState.tappingMaskId != nil { appState.tappingMaskId = nil }
                        else if appState.paintingMaskId != nil { appState.paintingMaskId = nil }
                        else if appState.healToolActive { appState.healToolActive = false }
                    }
                }
                previewFooter
                if appState.folderPhotos.count > 1 {
                    FilmstripView(photos: appState.visiblePhotos,
                                  current: appState.imageURL,
                                  // Two thirds of the pane. The strip may take most of the window
                                  // when someone is culling rather than editing, but never so much
                                  // that the photograph it is a strip OF has nowhere left to go.
                                  maxHeight: paneHeight * 0.66,
                                  editedURLs: appState.editedURLs,
                                  thumbnail: appState.thumbnail(for:),
                                  onSelect: { url, extend, toggle in
                                      appState.stripClick(url, extend: extend, toggle: toggle)
                                  },
                                  selected: appState.selectedPhotos,
                                  onTrash: { appState.requestTrash($0) },
                                  onDismiss: { appState.dismiss($0) },
                                  flags: appState.flags,
                                  totalCount: appState.folderPhotos.count,
                                  keeperCount: appState.keeperCount,
                                  rejectCount: appState.rejectCount,
                                  onFlag: { url, flag in appState.setFlag(flag, for: url) },
                                  filter: $appState.stripFilter,
                                  softURLs: Set(appState.focus.filter { $0.value.isSoft }.keys),
                                  softCount: appState.softCount,
                                  scanProgress: appState.focusScanProgress,
                                  scanETA: appState.focusScanETA,
                                  onScanFocus: appState.scanFocus,
                                  sharpest: appState.sharpestInRun,
                                  bestNeedsScan: appState.bestFilterNeedsScan,
                                  bestNote: appState.bestFilterNote ?? "",
                                  exposureConcerns: appState.exposureConcerns(for:),
                                  scanNote: appState.scanNote(for:),
                                  spokenDescription: appState.spokenDescription(for:),
                                  sortKey: $appState.photoSort,
                                  sortReversed: $appState.photoSortReversed,
                                  grouping: $appState.stripGrouping,
                                  groups: appState.stripGroups,
                                  canGroupByPlace: appState.canGroupByPlace,
                                  sortPending: appState.sortOrderPending,
                                  onExpand: appState.filmstripDidExpand)
                    // THE STRIP GETS ITS HEIGHT FIRST, and the photograph takes what is left.
                    // Without this the preview — which asks for every point it can get — wins the
                    // negotiation, and a strip dragged open to six rows is simply clipped by the
                    // bottom of the window: the rows exist, they are drawn, and you cannot see
                    // them. Layout priority inverts that, so dragging the strip taller shrinks the
                    // photograph, which is what dragging it is *for*.
                    .layoutPriority(1)
                }
            }
            .frame(minWidth: 460)
            .background(Theme.base)
            // The column's own height, handed to the filmstrip so it knows how far it may grow.
            // Read from a background rather than by wrapping the column: a `GeometryReader` in the
            // layout would take the column over, and an earlier attempt to keep it out of the way
            // by pinning it to zero height duly reported zero — which clamped the strip to a single
            // row. A background is offered exactly the size of what it sits behind.
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { paneHeight = geo.size.height }
                        .onChange(of: geo.size.height) { _, h in paneHeight = h }
                }
            )

    }

    /// THE PANEL COMES OFF, and the photograph takes the room.
    ///
    /// Reported as "edit panel needs to be able to be collapsed so you have more room to see edited
    /// photo — too small now". 360 points of a 1432-point window is a quarter of it, permanently,
    /// whether or not anything in there is being used. Judging a photograph and adjusting one are
    /// different activities, and only the second needs the sliders.
    ///
    /// The whole `HSplitView` is swapped out rather than one of its panes — see `canvasColumn` for
    /// why a conditional pane silently does nothing.
    private var workspace: some View {
        Group {
            if panelCollapsed {
                canvasColumn
            } else {
                // NOT `HSplitView`, because it would not do as it was told.
                //
                // Asked for twice — "like the smaller panel size to be the default", then "still
                // larger than I like" — and `idealWidth: 280` did not produce 280. `HSplitView`
                // treats an ideal width as a hint and divides the leftover between its panes, so at
                // the 940 pt minimum window the panel took about 470 pt whatever it was asked for.
                // A plain `.frame(width:)` gets the number honoured but takes the drag away, which
                // was the complaint before that ("you have to click a button not drag").
                //
                // An `HStack` with its own handle gets both, plus the thing neither `HSplitView`
                // arrangement could do: **the width is remembered**. Dragging the panel is a
                // statement about how someone works, and making them repeat it every morning is the
                // mistake `FilmstripFold` exists to avoid.
                HStack(spacing: 0) {
                    canvasColumn
                    panelDivider
                    SidebarPanel(appState: appState)
                        // The live value wins while dragging; the stored one the rest of the time.
                        .frame(width: liveWidth ?? panelWidth)
                        // NO `.clipped()` HERE, and that is the lesson rather than an omission.
                        //
                        // The panel was narrowed to 280 without the panel's *contents* being made to
                        // work at 280 — the slider rows, the mask grid, the repair toggles all still
                        // wanted their old width. Clipping turned that overflow into a clean cut
                        // straight through every control: "Fusion +55" halved, "Backgr…", a sliced
                        // "4 SPOTS", sliders running off the edge. It looked like a rendering fault,
                        // and it was rightly rejected on sight.
                        //
                        // Clipping hides a layout problem instead of solving one. The width now
                        // starts where the contents actually fit; making it genuinely narrow is a
                        // pass over those controls, not a smaller number here.
                        // Glass, and a rim lit along the temperature curve. The panel is the largest
                        // piece of chrome and it sits beside the photograph rather than under it, so
                        // it is the right place for the material to read.
                        //
                        // A blackbody wash sits UNDER the material: warm at the top where the panel
                        // meets the header, cooling as it falls. Two percent at its strongest — far
                        // too little to name a colour, just enough that the glass has something to
                        // refract and the panel stops reading as a flat grey slab. Without it a
                        // material over a dark app on a dark desktop has nothing to blur and looks
                        // identical to the opaque fill it replaced.
                        .background {
                            LinearGradient(colors: [Theme.warm.opacity(0.05),
                                                    Theme.cool.opacity(0.035)],
                                           startPoint: .top, endPoint: .bottom)
                                .background(Theme.glassSurface)
                        }
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Theme.rimLight).frame(width: 1)
                        }
                }
            }
        }
        // The way back in, when there is no panel to put a button on. Sits over the top-right of the
        // canvas — the corner the panel used to occupy, so the eye is already there.
        .overlay(alignment: .topTrailing) {
            if panelCollapsed {
                Button(action: { togglePanel() }) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.inkDim)
                        .padding(8)
                        .background(Circle().fill(Theme.surface.opacity(0.9)))
                        .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(14)
                .help("Show the edit panel (⌥⌘P)")
                .accessibilityLabel("Show the edit panel")
            }
        }
    }

    /// Whether the edit panel is hidden. Remembered between launches: someone who works with it shut
    /// is telling you how they work, and making them say it again every morning is the same mistake
    /// the filmstrip's fold made before `FilmstripFold` existed.
    @AppStorage("panel.collapsed") private var panelCollapsed = false

    /// How wide the edit panel is, in points, remembered between launches.
    ///
    /// **300 by default**, down from the 360 it was pinned at when the width could not be changed at
    /// all.
    ///
    /// 300 specifically, and not a round guess: while the panel was briefly an `HSplitView` pane
    /// with `minWidth: 300`, that lower bound is the size it got dragged to and kept — "before you
    /// started editing the panel that was the smallest size that i liked, and you could drag to that
    /// size as the minimum". So the size that was reached by dragging is now the size it opens at,
    /// and the range still goes narrower for anyone who wants it.
    ///
    /// Clamped on the way in as well as on the way out, so a value edited by hand in defaults — or
    /// left behind by a future change to the bounds — cannot produce a panel that swallows the
    /// window or one too narrow to read.
    /// 360 is where the panel's contents currently fit. Narrower is a content problem, not a number.
    @AppStorage("panel.width") private var panelWidth: Double = 360

    /// The lower bound is 340 because that is the narrowest the *existing* controls survive. It was
    /// briefly 260, which produced a panel whose every row was sliced off at the edge. Lower it when
    /// the controls inside can take it, and not before.
    private static let panelWidthRange: ClosedRange<Double> = 340...560

    /// The width while a drag is in flight, kept out of `UserDefaults` so the gesture stays smooth.
    /// Nil when nothing is being dragged, at which point `panelWidth` is the truth.
    @State private var liveWidth: Double?

    /// The width the current drag began at. Nil when no drag is in flight.
    @State private var panelWidthStart: Double?

    /// The drag handle between the photograph and the panel.
    ///
    /// Two points of hairline with a wider invisible grab area, because a divider that is as easy to
    /// grab as it is to see would have to be thick enough to be furniture. `onHover` swaps the
    /// cursor so it advertises itself the way a Mac divider does.
    private var panelDivider: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: 1)
            .overlay(
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 10)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        // IN GLOBAL COORDINATES, and this is the whole fix for the jumping.
                        //
                        // A `DragGesture` reports `translation` relative to the view it is attached
                        // to — and this view is the divider, which MOVES as the drag resizes the
                        // panel. So each frame measured the pointer against a handle that had just
                        // shifted underneath it, the translation partly cancelled itself, and the
                        // panel stuttered and jumped instead of tracking the pointer. Reported as
                        // "doesn't move left to right without jumping".
                        //
                        // `.global` is a frame that does not move while the layout does, so the
                        // translation means what it says.
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                // Anchored to the width the drag STARTED at. `translation` is
                                // cumulative from the start of the gesture, so applying it to the
                                // live width on every change compounds it and the panel flies to a
                                // bound after a few pixels of movement.
                                let start = panelWidthStart ?? panelWidth
                                if panelWidthStart == nil { panelWidthStart = start }
                                // Dragging left widens the panel, hence the subtraction: the handle
                                // sits on the panel's leading edge.
                                let proposed = start - value.translation.width
                                // INTO `@State` DURING THE DRAG, NOT `@AppStorage`.
                                //
                                // Reported as "little glitchey when draging", and this was why: an
                                // `@AppStorage` write is a `UserDefaults` write, and this fires on
                                // every frame of the gesture. Sixty synchronous defaults writes a
                                // second, each one notifying every observer of that key, is a stutter
                                // you can feel in the drag. The live value is local; the preference
                                // is written once, on release, which is also the only moment it
                                // means anything.
                                liveWidth = min(max(proposed, Self.panelWidthRange.lowerBound),
                                                Self.panelWidthRange.upperBound)
                            }
                            .onEnded { _ in
                                if let settled = liveWidth { panelWidth = settled }
                                liveWidth = nil
                                panelWidthStart = nil
                            }
                    )
            )
    }

    private func togglePanel() {
        withAnimation(Motion.gated(Motion.standard, reduceMotion)) {
            panelCollapsed.toggle()
        }
    }

    private var beforeBadge: some View {
        Text("BEFORE")
            .font(Theme.mono(11, .semibold)).tracking(2).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.ink.opacity(0.75))).padding(30)
    }

    private var paintingBadge: some View {
        Text("PAINTING · drag to brush")
            .font(Theme.mono(11, .semibold)).tracking(1).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.glow.opacity(0.9))).padding(30)
    }

    /// Says what to do AND how to get out. An armed mode with no visible exit is a trap, and this
    /// one takes over the click the canvas otherwise uses for panning.
    ///
    /// The badge is the exit, and that is deliberate rather than decorative: `onExitCommand` below
    /// only fires when the canvas actually holds focus, which is not guaranteed once a slider or a
    /// text field in the panel has been touched. Escape is offered because it is what a Mac user
    /// will try first; the tappable badge is what makes the promise keepable either way.
    private var pickingBadge: some View {
        Text("SELECT · click a subject · esc or tap here to cancel")
            .font(Theme.mono(11, .semibold)).tracking(1).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.glow.opacity(0.9))).padding(30)
            .contentShape(Capsule())
            .onTapGesture { appState.pickingInstance = false }
            .help("Cancel selecting")
    }

    private var seedingBadge: some View {
        Text("WAND · click the thing you want · esc or tap here to cancel")
            .font(Theme.mono(11, .semibold)).tracking(1).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.glow.opacity(0.9))).padding(30)
            .contentShape(Capsule())
            .onTapGesture { appState.seedingMaskId = nil }
            .help("Cancel picking a point")
    }

    /// Same contract as the other armed modes. Says ⌥ out loud because it is the half of the tool
    /// nobody would guess, and "finish" rather than "cancel" because the taps already made stay.
    private var tappingBadge: some View {
        Text("OBJECT · click to add · ⌥-click to take away · esc or tap here to finish")
            .font(Theme.mono(11, .semibold)).tracking(1).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.glow.opacity(0.9))).padding(30)
            .contentShape(Capsule())
            .onTapGesture { appState.tappingMaskId = nil }
            .help("Finish selecting")
    }

    /// Same contract as the other armed modes: says what to do and how to get out, and the badge
    /// itself is the exit for when the canvas has lost focus and Escape will not fire.
    private var healingBadge: some View {
        Text("HEAL · click a blemish · esc or tap here to finish")
            .font(Theme.mono(11, .semibold)).tracking(1).foregroundColor(Theme.base)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.glow.opacity(0.9))).padding(30)
            .contentShape(Capsule())
            .onTapGesture { appState.healToolActive = false }
            .help("Finish healing")
    }

    /// Which subject the pointer is over in the mask list, outlined on the photo. "Person 2" names
    /// nobody until you can see which one it is, and picking the wrong row means an edit landing on
    /// the wrong face.
    @ViewBuilder
    private func subjectHighlightOverlay(in container: CGSize) -> some View {
        if !appState.showingOriginal, let id = appState.highlightedInstanceId,
           let instance = appState.subjectInstances.first(where: { $0.id == id }) {
            let rect = appState.imageRect(in: container)
            SubjectHighlight(instance: instance, imageFrame: rect,
                             normToView: { appState.normToView($0, $1, in: rect) })
        }
    }

    /// Every healed spot, ringed, while the heal tool has the canvas.
    ///
    /// Only while the tool is active: a patch that worked should be invisible the rest of the time,
    /// and rings over a photograph are clutter for every second you are not asking where they are.
    /// The tool being a mode is what makes that unambiguous — the old version keyed this on hover
    /// over the controls, so the rings vanished the moment you looked at the picture.
    @ViewBuilder
    private func repairSpotOverlay(in container: CGSize) -> some View {
        if appState.healToolActive, !appState.showingOriginal, !appState.healSpots.isEmpty {
            let rect = appState.imageRect(in: container)
            ZStack(alignment: .topLeading) {
                ForEach(Array(appState.healSpots.enumerated()), id: \.offset) { _, spot in
                    // A RING, not a disc: the point is to see what is inside it and judge the
                    // patch. Filling it would hide the only evidence.
                    let centre = appState.normToView(spot.x, spot.y, in: rect)
                    let radius = max(9, spot.radius * min(rect.width, rect.height) * 2.2)
                    Circle()
                        .stroke(Theme.glow.opacity(0.9), lineWidth: 1.5)
                        .frame(width: radius * 2, height: radius * 2)
                        .position(centre)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    /// On-canvas handles for the selected radial / graduated mask — drag directly on the image to
    /// place, size, and rotate the mask instead of nudging sliders.
    @ViewBuilder
    private func maskCanvasOverlay(in container: CGSize) -> some View {
        if !appState.showingOriginal, let mid = appState.selectedUserMaskId,
           let m = appState.userMasks.first(where: { $0.id == mid }) {
            let rect = appState.imageRect(in: container)
            let center = appState.normToView(m.cx, m.cy, in: rect)
            switch m.kind {
            case .radial:
                // Divided by the same framed/source scale `resizeRadial` MULTIPLIES by. `radius`
                // is a fraction of the SOURCE short edge (masks live in source space, before
                // geometry), while `rect` is the FRAMED image on screen — so on a straightened
                // photo, where the auto-crop shrinks the frame, drawing without the divide made
                // the dashed circle jump smaller the instant you dragged the size handle, and stop
                // marking where the effect actually lands.
                let rPx = m.radius * min(rect.width, rect.height) / appState.framedToSourceScale
                Circle().stroke(Theme.glow.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .frame(width: rPx * 2, height: rPx * 2).position(center).allowsHitTesting(false)
                handle(at: center) { appState.moveMask(mid, to: appState.viewToNorm($0, in: rect).0,
                                                        appState.viewToNorm($0, in: rect).1) }
                handle(at: CGPoint(x: center.x + rPx, y: center.y), small: true) {
                    appState.resizeRadial(mid, edgeAt: $0, in: rect)
                }
            case .linear:
                let rad = m.angle * .pi / 180
                let dir = CGPoint(x: sin(rad), y: -cos(rad))            // gradient direction (0° = up)
                let perp = CGPoint(x: dir.y, y: -dir.x)
                let len = max(rect.width, rect.height)
                Path { p in
                    p.move(to: CGPoint(x: center.x - perp.x * len, y: center.y - perp.y * len))
                    p.addLine(to: CGPoint(x: center.x + perp.x * len, y: center.y + perp.y * len))
                }.stroke(Theme.glow.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .allowsHitTesting(false)
                handle(at: center) { appState.moveMask(mid, to: appState.viewToNorm($0, in: rect).0,
                                                        appState.viewToNorm($0, in: rect).1) }
                handle(at: CGPoint(x: center.x + dir.x * 54, y: center.y + dir.y * 54), small: true) {
                    appState.rotateLinear(mid, handleAt: $0, in: rect)
                }
            case .instance, .skin:
                // No handles — the shape is the subject's, not something to drag. But show WHICH
                // subject: the sliders below say "Exposure", and on a frame with three people
                // there is otherwise nothing on screen saying whose. A skin mask scoped to one
                // person gets the same box for the same reason; scoped to everyone it has no
                // instanceId, the lookup below finds nothing, and no box is drawn.
                //
                // GATED ON THE OVERLAY TOGGLE, and that is the fix for a real complaint: this box
                // used to be drawn for as long as the mask was selected, with nothing anywhere
                // that would put it away. The Overlay button (O) hid the red and left the box
                // sitting on the photograph, so the only control that removed it was the mask's
                // trash can — which takes the edits with it. The box is a label saying where the
                // mask falls, exactly like the red is, so it belongs to the same switch. The
                // radial and linear guides above are deliberately NOT gated: those are handles you
                // drag, and hiding a control is a different thing from hiding an annotation.
                if appState.showMaskOverlay,
                   let instance = appState.subjectInstances.first(where: { $0.id == m.instanceId }) {
                    SubjectHighlight(instance: instance, imageFrame: rect,
                                     normToView: { appState.normToView($0, $1, in: rect) })
                }
            case .wand:
                // A crosshair on the seed. There is nothing to drag — the region is grown, not
                // shaped — but WHERE YOU CLICKED is the one input a wand has, and a tolerance that
                // suddenly takes half the frame reads as a broken slider until you can see that the
                // seed landed on the sand rather than the rock. Gated on the overlay toggle because
                // it is an annotation and not a handle, the same rule the instance highlight follows.
                if appState.showMaskOverlay {
                    Path { p in
                        p.move(to: CGPoint(x: center.x - 7, y: center.y))
                        p.addLine(to: CGPoint(x: center.x + 7, y: center.y))
                        p.move(to: CGPoint(x: center.x, y: center.y - 7))
                        p.addLine(to: CGPoint(x: center.x, y: center.y + 7))
                    }
                    .stroke(Color.white, lineWidth: 1)
                    .shadow(color: .black.opacity(0.8), radius: 1)
                }
            case .object:
                // Every tap, marked: a filled dot on the object, a ring with a bar through it where
                // a piece was taken off. The taps ARE this mask, so when the selection surprises you
                // the first question is where they landed. An annotation, so behind the overlay
                // toggle like the wand's crosshair.
                if appState.showMaskOverlay {
                    ForEach(Array(m.objectInclude.enumerated()), id: \.offset) { _, tap in
                        Circle().fill(Theme.glow)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                            .frame(width: 9, height: 9)
                            .shadow(color: .black.opacity(0.8), radius: 1)
                            .position(appState.normToView(tap.x, tap.y, in: rect))
                            .allowsHitTesting(false)
                    }
                    ForEach(Array(m.objectExclude.enumerated()), id: \.offset) { _, tap in
                        let at = appState.normToView(tap.x, tap.y, in: rect)
                        ZStack {
                            Circle().stroke(Color.white, lineWidth: 1.5)
                            Rectangle().fill(Color.white).frame(width: 7, height: 1.5)
                        }
                        .frame(width: 11, height: 11)
                        .shadow(color: .black.opacity(0.8), radius: 1)
                        .position(at)
                        .allowsHitTesting(false)
                    }
                }
            case .brush, .colorRange, .luminance, .background, .subject, .sky:
                EmptyView()
            }
        }
    }

    private func handle(at p: CGPoint, small: Bool = false, onDrag: @escaping (CGPoint) -> Void) -> some View {
        let d: CGFloat = small ? 13 : 17
        return Circle().fill(Theme.glow)
            .overlay(Circle().stroke(.white, lineWidth: 1.5))
            .frame(width: d, height: d).position(p)
            .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { onDrag($0.location) })
    }

    private var previewFooter: some View {
        return VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(appState.selectedCandidateId?.capitalized ?? "—")
                    .font(Theme.ui(16, .semibold)).foregroundColor(Theme.ink)
                Spacer()
                // Zoom control (pinch or double-click also work).
                HStack(spacing: 6) {
                    Button(action: { appState.showMaskOverlay.toggle(); appState.onEdit() }) {
                        HStack(spacing: 4) {
                            Image(systemName: appState.showMaskOverlay ? "eye.fill" : "eye")
                                .font(.system(size: 10))
                            Text("Overlay")
                                .font(Theme.ui(10, appState.isOverlayShowing ? .semibold : .regular))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundColor(appState.isOverlayShowing ? Theme.glow : Theme.inkDim)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(
                            Capsule().fill(appState.isOverlayShowing ? Theme.glow.opacity(0.15) : Theme.surface2)
                                .overlay(Capsule().stroke(appState.isOverlayShowing ? Theme.glow.opacity(0.6) : Theme.hairline, lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Mask Overlay (O)")

                    Button(action: { appState.setZoom(appState.zoom - 0.5); zoomStart = appState.zoom }) {
                        Image(systemName: "minus.magnifyingglass").foregroundColor(Theme.inkDim)
                    }.buttonStyle(.plain)
                    .help("Zoom out").accessibilityLabel("Zoom out")
                    Text("\(Int(appState.zoom * 100))%").font(Theme.mono(10)).foregroundColor(Theme.inkDim).frame(width: 40)
                    Button(action: { appState.setZoom(appState.zoom + 0.5); zoomStart = appState.zoom }) {
                        Image(systemName: "plus.magnifyingglass").foregroundColor(Theme.inkDim)
                    }.buttonStyle(.plain)
                    .help("Zoom in").accessibilityLabel("Zoom in")
                    if appState.zoom > 1.01 {
                        Button(action: { appState.resetZoom(); zoomStart = 1 }) {
                            Text("Fit").font(Theme.ui(10, .semibold)).foregroundColor(Theme.glow)
                        }.buttonStyle(.plain)
                    }
                }
                Spacer()
                TemperatureLabel(appState: appState)
            }
            LiveTemperatureRail(appState: appState)
            // Craft self-check: each flagged problem gets a one-click Fix.
            //
            // Deliberately NOT animated. These flags appear and disappear as the craft check
            // re-runs behind a drag, so a transition here would be a row of warnings fading in and
            // out under the photograph the whole time a slider is moving.
            if !appState.activeCraftIssues.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    // Only once there is more than one problem. With a single flag the button
                    // beside it says exactly what will happen, and "Fix all" would be the same
                    // click wearing a vaguer word.
                    if appState.activeCraftIssues.count > 1 {
                        HStack(spacing: 8) {
                            Image(systemName: "checklist")
                                .font(.system(size: 10)).foregroundColor(Theme.inkDim)
                            Text("\(appState.activeCraftIssues.count) craft flags")
                                .font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                            Spacer(minLength: 4)
                            Button(action: { appState.applyFixAll() }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "wand.and.stars")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text("Fix all").font(Theme.ui(10, .semibold))
                                }
                                .foregroundColor(Theme.base)
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .background(Capsule().fill(Theme.glow))
                            }
                            .buttonStyle(.plain)
                            .disabled(appState.fixInProgress)
                            .opacity(appState.fixInProgress ? 0.45 : 1)
                            .animation(Motion.gated(Motion.quick, reduceMotion),
                                       value: appState.fixInProgress)
                            .accessibilityIdentifier("fix-all")
                            // "frame-wide", because subject flags are excluded by construction:
                            // `CraftFix.deferredForSubject` permanently defers .subjectFlat,
                            // .subjectTooDark and .subjectBlown, while this button appears whenever
                            // there is more than one flag of any kind. On a backlit portrait it was
                            // offering to fix flags it provably would not touch.
                            .help("Work through the frame-wide flags in one step, worst damage "
                                  + "first — clipping, then tone, then colour and skin. "
                                  + "Subject flags keep their own Fix.")
                        }
                    }
                    ForEach(appState.activeCraftIssues, id: \.self) { issue in
                        HStack(spacing: 8) {
                            // Theme.warn, not red: a craft flag is a question for the photographer,
                            // and it wears the same colour as the soft-focus marker in the strip.
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 10)).foregroundColor(Theme.warn)
                            Text(issue.message).font(Theme.mono(10)).foregroundColor(Theme.inkDim)
                                .accessibilityIdentifier("flag.\(issue.rawValue)")
                            Spacer(minLength: 4)
                            // A FIX BUTTON IS A PROMISE. The subject corrections run into hard
                            // ceilings (±2 EV on the mask), and once one is spent, clicking again
                            // cannot do anything — which is precisely how "I click fix, it applies
                            // a change, I click again, and it never fixes" felt from the outside.
                            // So the button is withdrawn and the row says why instead.
                            if appState.canFix(issue) {
                                Button(action: { appState.applyFix(issue) }) {
                                    Text("Fix").font(Theme.ui(10, .semibold)).foregroundColor(Theme.base)
                                        .padding(.horizontal, 10).padding(.vertical, 3)
                                        .background(Capsule().fill(Theme.glow))
                                }
                                .buttonStyle(.plain)
                                .disabled(appState.fixInProgress)
                                .opacity(appState.fixInProgress ? 0.45 : 1)
                                .accessibilityIdentifier("fix.\(issue.rawValue)")
                            } else {
                                Text("no fix").font(Theme.mono(9)).foregroundColor(Theme.inkDim)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Capsule().stroke(Theme.inkDim.opacity(0.35), lineWidth: 1))
                                    // Two different reasons wore one sentence. A subject flag with
                                    // no person segmentation never had a correction ATTEMPTED —
                                    // saying it "is already as far as it goes" describes a fix that
                                    // never ran. Live case, not a corner: Vision's face detector
                                    // fires on animals, so a cat portrait raises .subjectTooDark
                                    // with hasPerson false.
                                    .help(appState.hasPerson
                                          ? "\(Branding.displayName)'s automatic correction for this is already as far "
                                            + "as it goes — from here it's a manual adjustment"
                                          : "No subject \(Branding.displayName) can isolate in this frame — "
                                            + "this one needs a mask you draw")
                            }
                        }
                    }
                }
            }
            HStack(spacing: 10) {
                // The row SCROLLS rather than squeezing. Now that each label holds its own width
                // (see `toolbarLabel`), a narrow window would otherwise push the right-hand buttons
                // off the edge with no way to reach them. Export stays outside the scroller because
                // it is the one button that must never be the one that got pushed off.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                // Discoverable way to bring in a photo from a different folder. The filmstrip only
                // ever shows the folder you arrived from, so without this the only routes out were
                // ⌘O or a drag — neither of them visible.
                Button(action: appState.chooseAndOpen) { toolbarLabel("Open", filled: false) }
                    .buttonStyle(.plain)
                    .help("Open another photo or folder (⌘O)")
                Button(action: appState.closeCurrentPhoto) { toolbarLabel("Close", filled: false) }
                    .buttonStyle(.plain)
                    .help("Close this photo — your edit is saved")
                // Only when there is something to export. A button that reports "nothing edited yet"
                // is a button that exists to disappoint.
                if appState.isExporting {
                    Button(action: appState.cancelExport) {
                        toolbarLabel("Stop export", filled: false)
                    }
                    .buttonStyle(.plain)
                    .help("Stop after the frame being written. Files already written stay.")
                } else if !appState.exportScope().isEmpty {
                    Button(action: openExportEditedPanel) {
                        toolbarLabel(appState.exportButtonLabel, filled: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("export-edited")
                    .help(appState.exportEditedHelp)
                }
                // APPLYING A LOOK TO THE SHOOT NO LONGER ASKS FOR A FOLDER, because it no longer
                // writes anything into one. It sets the shoot's look — one record — and the strip
                // and canvas resolve it per frame from there. Export is what makes files, and it is
                // one button along.
                if appState.folderPhotos.count > 1 {
                    Button(action: { appState.requestApply() }) {
                        toolbarLabel(appState.applyButtonLabel, filled: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("apply")
                    .help(appState.applyButtonHelp)
                    // The Keep scope used to live in the batch panel's accessory. With no panel it
                    // has to be visible before the button is pressed, not after — and it is
                    // meaningless while frames are selected, because a selection IS the scope.
                    if appState.selectedPhotos.isEmpty && appState.keeperCount > 0 {
                        Toggle(isOn: $appState.batchKeepersOnly) {
                            Text("Kept only (\(appState.keeperCount))").font(Theme.ui(11))
                        }
                        .toggleStyle(.checkbox)
                        .foregroundColor(Theme.inkDim)
                        .help("Apply the look to just the \(appState.keeperCount) frame"
                              + "\(appState.keeperCount == 1 ? "" : "s") flagged Keep")
                    }
                    // Only when there is something to carry: the open frame has been adjusted by
                    // hand. It says what it does in the words someone who is not a photographer
                    // uses, and the tooltip says the part that matters — the adjustment is matched
                    // on each frame, not copied (D30).
                    if appState.isTouched {
                        Toggle(isOn: $appState.carryAdjustments) {
                            Text("With my adjustments").font(Theme.ui(11))
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("carry-adjustments")
                        .foregroundColor(Theme.inkDim)
                        .help("Carry what you changed on this photo — brighter, warmer, the people "
                              + "lifted — to the rest. Each frame gets the same change made with its own "
                              + "settings, not a copy of yours.")
                    }
                    if appState.shootLook != nil {
                        Button(action: { appState.clearShootLook() }) {
                            toolbarLabel("Clear look", filled: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("clear-look")
                        .help("Take the look back off this shoot. Hand-made edits are left alone.")
                    }
                    if !appState.selectedPhotos.isEmpty {
                        Button(action: { appState.clearSelection() }) {
                            toolbarLabel("Deselect", filled: false)
                        }
                        .buttonStyle(.plain)
                        .help("Clear the strip selection — actions go back to covering the whole shoot")
                    }
                    // A background read is someone's fans spinning up. It says so, and it stops.
                    // Two wordings, because they are two promises: the sweep is "your whole shoot,
                    // because you pressed Apply"; the neighborhood is "the frames around where you
                    // are, so the next arrow key doesn't wait" — and its total re-baselines as you
                    // move, which without the words "ahead" read as a broken counter.
                    if appState.isReadingShoot {
                        Button(action: { appState.stopReadingShoot() }) {
                            toolbarLabel(appState.isSweepingShoot
                                ? "Reading the shoot \(appState.shootReadDone)/\(appState.shootReadTotal) — stop"
                                : "Reading ahead \(appState.shootReadDone)/\(appState.shootReadTotal) — stop",
                                         filled: false)
                        }
                        .buttonStyle(.plain)
                        .help(appState.isSweepingShoot
                              ? "Reading each frame now so export doesn't have to. Safe to stop — "
                                + "anything unread is simply read at export instead."
                              : "Reading the \(ReadAheadQueue.neighborhoodSize) frames around this one "
                                + "so the next arrow key doesn't wait. Safe to stop — a stopped "
                                + "read-ahead stays stopped until you Apply or change shoots.")
                    }
                }
                // Press and hold to see the untouched original. DragGesture(minimumDistance:0) is
                // a reliable press-and-hold (onLongPressGesture's `pressing` state is flaky).
                toolbarLabel(appState.showingOriginal ? "Original" : "Hold to compare",
                             filled: appState.showingOriginal)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !appState.showingOriginal { appState.showingOriginal = true } }
                        .onEnded { _ in appState.showingOriginal = false })
                // Holding against the ORIGINAL is one question; holding Kelvin's answers against
                // each other is the other one, and it is the question this app is for. It sits
                // next to its neighbour because they are the same gesture of the mind.
                if appState.canCompare {
                    Button { appState.toggleCompare() } label: {
                        toolbarLabel(appState.comparing ? "Comparing" : "Compare",
                                     filled: appState.comparing)
                    }
                    .buttonStyle(.plain)
                    .help("See Kelvin's interpretations side by side, large, and choose one. (C)")
                }
                    }
                    .padding(.trailing, 4)
                }
                Spacer(minLength: 0)
                // Only on frames that HAVE a position — most don't, and a checkbox governing
                // nothing reads as broken. Off means the shared file carries no GPS; camera and
                // exposure EXIF travel either way. Adjacent to Share rather than buried in a
                // panel, because a share has no panel and the choice must be visible before the
                // press, not discovered after the send.
                if appState.capture.location != nil {
                    Toggle(isOn: $appState.shareIncludeLocation) {
                        Text("Include location").font(Theme.ui(11))
                    }
                    .toggleStyle(.checkbox)
                    .foregroundColor(Theme.inkDim)
                    .help("Send this photo's GPS position along when sharing. Off, the shared "
                          + "file keeps the camera and exposure details but not where it was taken.")
                }
                Button(action: shareCurrentPhoto) {
                    // `toolbarLabel` with a spinner in front while the full-res render runs —
                    // the render is seconds, and a button that looks pressable during it invites
                    // the second press the guard then has to swallow.
                    HStack(spacing: 6) {
                        if appState.isPreparingShare {
                            ProgressView().controlSize(.small).tint(Theme.glow)
                        }
                        Text(appState.isPreparingShare ? "Rendering…" : "Share")
                            .font(Theme.ui(12, .semibold))
                            .foregroundColor(Theme.ink)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(
                        Capsule().fill(Theme.surface2)
                            .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
                    )
                    // Under the button, not beside it, so the services menu drops from the
                    // control the click landed on.
                    .background(ShareAnchor(presenter: sharePresenter))
                }
                .buttonStyle(.plain)
                .disabled(appState.isPreparingShare)
                // The size/format confession Export earned (its label reads "Export 2048 px" when
                // capped) extends to Share here: the shared file honours the SAME persisted export
                // settings, and a user who once exported small must not text small forever without
                // being told. Same fact, same place the eye goes for it.
                .help("Render this photo with its edit and hand it to Messages, AirDrop or Mail — "
                      + "as a \(appState.exportLongEdge > 0 ? "\(appState.exportLongEdge) px" : "full-resolution")"
                      + " .\(appState.exportFormat.fileExtension), the same file Export would write. "
                      + "The file goes to a temporary folder, never beside your originals.")
                Button(action: openExportPanel) {
                    toolbarLabel(appState.exportOneButtonLabel, filled: true)
                }
                    .buttonStyle(.plain)
                    .help(appState.exportOneButtonHelp)
            }
        }
        .padding(20)
        // Rim on the TOP edge here, unlike the header: this strip sits below the photograph, so the
        // lit edge is the one facing it. The light in this app always faces the picture.
        .glassSurface(edge: .top)
    }

    /// Deliberately still text-only, unlike every other button in this pass.
    ///
    /// Measured, these five pills already come to 557 pt and the preview pane is only 580 pt wide
    /// when the window is at its 940 pt minimum — and less than that once the splitter is dragged.
    /// A glyph each costs ~20 pt, which buys truncated labels at the app's own default size. An
    /// icon that pushes the word it is helping off the end of the button is not helping.
    private func toolbarLabel(_ text: String, filled: Bool) -> some View {
        Text(text)
            .font(Theme.ui(12, .semibold))
            .foregroundColor(filled ? Theme.base : Theme.ink)
            // ONE LINE, ALWAYS — the same rule as `lookChip`, and here it prevents something far
            // uglier. Narrow the window and SwiftUI squeezed these buttons rather than letting the
            // row overflow, so "Export full-res" wrapped to one character per line and the toolbar
            // became a wall of vertical text. A button's label is not a paragraph; it has one width
            // and the layout has to work around it.
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(
                Capsule().fill(filled ? Theme.glow : Theme.surface2)
                    .overlay(Capsule().stroke(filled ? Color.clear : Theme.hairline, lineWidth: 1))
            )
    }

    static func bandColor(_ band: String) -> Color {
        switch band {
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "aqua": return .cyan
        case "blue": return .blue
        case "purple": return .purple
        default: return Color(red: 1, green: 0.2, blue: 0.85)   // magenta
        }
    }

    /// Render, then hand the file to the system picker. No panel in between: the render decides
    /// nothing a panel would ask, and its failure modes already speak through the status line.
    private func shareCurrentPhoto() {
        Task {
            if let url = await appState.renderCurrentPhotoForSharing() {
                // Wired per share, so the callback always closes over the CURRENT app state.
                sharePresenter.onDidChoose = { [weak appState] in
                    guard let appState,
                          appState.imageURL == appState.pendingSharePickURL else { return }
                    appState.recordCurrentPick()
                }
                sharePresenter.present([url])
            }
        }
    }

    private func openExportPanel() {
        let panel = NSSavePanel()
        // The format the popup is currently set to, not a fixed pair. Hard-coded to [.jpeg, .png],
        // the panel renamed a HEIC or 16-bit TIFF export to `.jpeg` on the way out while
        // `ImageWriter` went on encoding the chosen format into it. Kept in step from
        // `ExportTarget.refresh` for every later change to the popup.
        panel.allowedContentTypes = [appState.exportFormat.contentType]
        // Suggest a name that says what the photo IS — still fully editable in the panel.
        panel.nameFieldStringValue = appState.suggestedExportName(ext: appState.exportFormat.fileExtension)
        // The one thing about an export that is not visible in the file you get back.
        //
        // In the panel rather than in the sidebar, because it is a property of THIS export and the
        // moment you are deciding it is the moment you are choosing where the file goes. It also
        // covers the batch, which writes hundreds of files from the same setting — so the checkbox
        // that says what travels has to be somewhere you meet before either.
        panel.accessoryView = PanelAccessories.exportOptions(appState, savePanel: panel)

        // OPEN BESIDE THE PHOTOGRAPH, IN ITS OWN "Edited" FOLDER.
        //
        // This used to open wherever the save panel happened to have been last, which for a shoot
        // opened from a card is somewhere else entirely — an export from Tuesday's job landing in
        // Monday's folder is the kind of mistake nobody notices until a client does. The answer a
        // photographer wants nine times in ten is "next to the originals, but not among them", and
        // it is the same answer the group export already gives.
        //
        // The folder has to exist for `directoryURL` to point at it, so it is created here rather
        // than at write time — and removed again below if the export is cancelled and nothing
        // landed in it, because a folder that appears merely because you opened a panel and
        // changed your mind is litter.
        var createdFolder: URL?
        if let source = appState.imageURL?.deletingLastPathComponent() {
            let edited = source.appendingPathComponent(Branding.exportFolderName, isDirectory: true)
            if !FileManager.default.fileExists(atPath: edited.path) {
                if (try? FileManager.default.createDirectory(at: edited,
                                                             withIntermediateDirectories: true)) != nil {
                    createdFolder = edited
                }
            }
            if FileManager.default.fileExists(atPath: edited.path) { panel.directoryURL = edited }
        }

        let choice = panel.runModal()
        // Only a folder THIS call created, and only while it is still empty. Never a folder that
        // was already there, and never one the export has just written into.
        if let createdFolder,
           (try? FileManager.default.contentsOfDirectory(atPath: createdFolder.path))?.isEmpty == true,
           choice != .OK {
            try? FileManager.default.removeItem(at: createdFolder)
        }
        if choice == .OK, let url = panel.url {
            Task { await appState.exportFullResolution(to: url) }
        }
    }

    /// Where the edited photographs go.
    ///
    /// A save panel rather than a folder chooser, so the destination arrives PRE-NAMED and visible:
    /// it opens on the shoot's own folder with "Edited" already typed. The principle is that nothing
    /// is ever written somewhere the user has not seen named — but they should not have to type it
    /// either, and the answer is the same nine times in ten.
    ///
    /// Writing into the shoot's own folder is refused downstream by `Destination.prepare`, which
    /// compares filesystem identity; a subfolder is safe and the originals cannot be touched.
    private func openExportEditedPanel() {
        let panel = NSSavePanel()
        panel.title = "Export edited photos"
        panel.message = "Choose a folder for the edited copies. Your originals are never modified."
        panel.nameFieldLabel = "Folder:"
        // The same constant the single-photo export opens into, so exporting one frame and then the
        // whole shoot puts both in one place rather than in "Edited" and "Edits".
        panel.nameFieldStringValue = Branding.exportFolderName
        panel.canCreateDirectories = true
        if let folder = appState.imageURL?.deletingLastPathComponent() {
            panel.directoryURL = folder
        }
        panel.accessoryView = PanelAccessories.exportOptions(appState, showScope: true)
        guard panel.runModal() == .OK, let target = panel.url else { return }
        appState.startExport(to: target)
    }
}
