import XCTest
import AppKit
import CoreImage
import KelvinCore
@testable import KelvinApp

/// What Undo, Redo and Reset leave on disk, and what a saved edit that cannot be read costs.
///
/// Batch export and the next launch both read the saved edit, not the canvas. So a step taken back
/// on screen and not on disk is a photograph that exports as something its owner undid — and an
/// edit file that fails to decode, answered as "no edit", is one the next save or reset destroys.
@MainActor
final class UndoPersistenceTests: XCTestCase {

    private func photo() -> URL {
        let url = URL(fileURLWithPath: "/kelvin-tests/\(UUID().uuidString)/_DSC0001.ARW")
        addTeardownBlock { EditStore.remove(for: url) }
        return url
    }

    /// A photograph in memory with one candidate up and owning the panel.
    private func session(owning url: URL) -> AppState {
        let s = AppState()
        s.folderPhotos = [url]
        s.proxyCI = CIImage(color: CIColor(red: 0.5, green: 0.45, blue: 0.4))
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        var recipe = Recipe.neutral
        recipe.id = "natural"
        s.candidates = [CandidateViewModel(id: "natural", label: "Natural", baseRecipe: recipe,
                                           previewImage: NSImage())]
        s.selectCandidate(id: "natural")
        s.loadedURL = url
        s.resetHistory()
        addTeardownBlock { s.resetReadAhead() }
        return s
    }

    private func nudgeExposure(_ s: AppState, owner: URL) {
        var g = s.edit
        g.exposureEV += 0.5
        s.edit = g
        s.onEdit()
        s.landCommit(token: s.pendingCommitToken, owner: owner)
    }

    func testUndoTakesTheEditOffDiskToo() throws {
        let url = photo()
        let s = session(owning: url)
        nudgeExposure(s, owner: url)
        XCTAssertNotNil(EditStore.load(for: url), "the edit was never saved")

        s.undo()
        XCTAssertFalse(s.isTouched)
        XCTAssertNil(EditStore.load(for: url), "Undo left the edit it took back on disk")
        XCTAssertFalse(s.editedURLs.contains(url), "and the filmstrip still calls the frame edited")

        s.redo()
        let saved = try XCTUnwrap(EditStore.load(for: url), "Redo did not put the edit back on disk")
        XCTAssertEqual(saved.global.exposureEV, s.edit.exposureEV, accuracy: 1e-9)
    }

    func testResetTakesTheEditOffDiskAndIsOneUndoStep() throws {
        let url = photo()
        let s = session(owning: url)
        nudgeExposure(s, owner: url)

        s.resetToCandidate()
        XCTAssertNil(EditStore.load(for: url), "Reset left the sliders it cleared on disk")
        XCTAssertTrue(s.canUndo)

        s.undo()
        XCTAssertTrue(s.isTouched, "undoing Reset did not bring the edit back")
        XCTAssertNotNil(EditStore.load(for: url))
    }

    /// A look is its sliders plus a curve and a conversion that hang off `activeLookId`. Undo used
    /// to restore the first and leave the second.
    func testUndoingALookTakesTheWholeLookOff() throws {
        let url = photo()
        let s = session(owning: url)
        let look = try XCTUnwrap(LookPreset.named("portra"))

        s.applyLook(look.id)
        s.landCommit(token: s.pendingCommitToken, owner: url)
        XCTAssertEqual(s.activeLookId, look.id)

        s.undo()
        XCTAssertNil(s.activeLookId, "Undo restored the look's sliders and left the look itself on")
        XCTAssertFalse(s.isTouched)
    }

    func testAnEditThatWillNotDecodeIsSetAsideNotDestroyed() throws {
        let url = photo()
        let file = EditStore.url(for: url)
        try Data(#"{"written_by": "a build newer than this one"}"#.utf8).write(to: file)
        let siblings = {
            (try? FileManager.default.contentsOfDirectory(atPath: EditStore.directory.path))?
                .filter { $0.hasPrefix(file.lastPathComponent + ".unreadable-") } ?? []
        }
        addTeardownBlock {
            for name in siblings() {
                try? FileManager.default.removeItem(at: EditStore.directory.appendingPathComponent(name))
            }
        }

        XCTAssertNil(EditStore.load(for: url))
        XCTAssertEqual(siblings().count, 1, "the unreadable edit was not kept")
        XCTAssertTrue(EditStore.edited(among: [url]).isEmpty,
                      "the filmstrip still claims an edit nothing can open")
    }
}
