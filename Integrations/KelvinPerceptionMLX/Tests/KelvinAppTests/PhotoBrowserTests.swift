import XCTest
import KelvinCore
@testable import KelvinApp

/// What the filmstrip lists when you open one photograph: the rest of the shoot sitting next to it.
///
/// The rule that matters is "what you can browse is what Kelvin can actually edit" — a strip that
/// offers a `.txt` or a `.mov` is offering a click that cannot work.
final class PhotoBrowserTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kelvin-browser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    @discardableResult
    private func touch(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent) }

    func testTheStripListsTheShootInFilenameOrder() throws {
        try touch("_DSC0010.ARW"); try touch("_DSC0002.ARW"); try touch("_DSC0001.ARW")
        let opened = dir.appendingPathComponent("_DSC0002.ARW")
        XCTAssertEqual(names(PhotoBrowser.siblings(of: opened)),
                       ["_DSC0001.ARW", "_DSC0002.ARW", "_DSC0010.ARW"],
                       "numeric-aware order — _DSC0010 sorts after _DSC0002, not between 0001 and 0002")
    }

    /// Non-photographs in the folder — a contact sheet PDF, a notes file, the Finder's own
    /// droppings — are not frames of the shoot and must not appear as ones.
    func testFilesKelvinCannotEditAreNotOfferedAsFrames() throws {
        let photo = try touch("_DSC0001.ARW")
        try touch("notes.txt"); try touch("contact-sheet.pdf"); try touch(".DS_Store")
        XCTAssertEqual(names(PhotoBrowser.siblings(of: photo)), ["_DSC0001.ARW"])
    }

    /// A photo whose folder Kelvin cannot read — or which is the only thing in it — still has to
    /// produce a strip containing itself. Returning nothing would leave the open photograph
    /// missing from its own filmstrip.
    func testThePhotoYouOpenedIsAlwaysInTheStrip() {
        let orphan = dir.appendingPathComponent("nowhere/_DSC0001.ARW")
        XCTAssertEqual(PhotoBrowser.siblings(of: orphan), [orphan])
    }
}
