import Foundation
import CryptoKit
import KelvinCore
import os

/// What the user did to a photo, in a form that survives quitting the app.
///
/// The values are absolute, not a diff against the candidate — a later engine version might
/// generate a different candidate, and the edit you made should not silently drift because of it.
struct SavedEdit: Codable {
    var styleId: String?
    var global: GlobalAdjustments
    var userMasks: [UserMaskVM]
    var maskEnabled: [String: Bool]
    var maskStrength: [String: Double]
    var straighten: Double
    var hsl: [String: HSLAdjustment]
    var blackAndWhite: BlackAndWhiteMix?
    /// Which look was active, so reopening restores it. This was the missing half of a shipped
    /// bug: `blackAndWhite` below was written but never read back, and the look id was not
    /// stored at all — so a mono-looked photo reopened in a new session silently returned to
    /// colour, and the next save then overwrote the sidecar's mono with nothing. Optional so
    /// every sidecar written before the field existed still decodes (and `apply` can usually
    /// recover the look for those from the mix itself).
    var lookId: String?
    /// Spots the user healed by hand, so they come back on reopen and can still be undone or
    /// deleted individually. The composed `recipe` below also carries them, but that copy is for
    /// rendering — this one is the editable list.
    ///
    /// Optional because an edit saved before the heal tool existed has no such key, and a
    /// non-optional field would make every one of those files fail to decode. It also replaces the
    /// old `removeDust` flag: that key is simply absent now, which older readers ignore.
    var healSpots: [HealSpot]?
    /// THE COMPOSED RECIPE, exactly as it was rendered.
    ///
    /// Everything above describes an edit relative to a candidate — the sliders you moved, the masks
    /// you drew — and none of it is sufficient on its own, because the candidate contributed the
    /// engine's auto-masks, its tone curve and its detail settings. Re-deriving those means
    /// re-running perception at about fifteen seconds a photograph, which is fine when you open one
    /// and absurd when you export forty.
    ///
    /// Optional so that sidecars written before this existed still decode. A photo whose sidecar
    /// predates it can be re-rendered by opening it once, and `exportEdited` says so by name rather
    /// than quietly producing different pixels.
    var recipe: Recipe?
    var savedAt: String
    /// Recorded for provenance and to spot a file that changed under us; not used for lookup.
    var contentHint: String?
}

/// Persists edits between launches.
///
/// **Deliberately not written next to your photos.** A sidecar beside the original is the usual
/// convention and the architecture is built for it, but silently creating files inside someone's
/// photography library is not a decision an app should make on its own. So edits live in the app's
/// own Application Support directory until the owner asks otherwise; the format is the same, so
/// pointing it at real sidecars later is a path change, not a rewrite.
///
/// Keyed by the photo's **path**, not its contents: hashing a folder of 60 MP RAWs just to draw the
/// filmstrip's "edited" dots would stall the UI, and path lookup is instant. The trade is that
/// moving or renaming a photo orphans its edit — recorded here so it's a known limit rather than a
/// surprise.
enum EditStore {

    private static let log = Logger(subsystem: Branding.bundleIdentifier, category: "EditStore")

    static let directory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let base = appSupport
            .appendingPathComponent(Branding.displayName)
            .appendingPathComponent("edits")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    private static func key(for photo: URL) -> String {
        let digest = SHA256.hash(data: Data(photo.standardizedFileURL.path.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }

    static func url(for photo: URL) -> URL {
        directory.appendingPathComponent(key(for: photo)).appendingPathExtension("json")
    }

    static func save(_ edit: SavedEdit, for photo: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(edit).write(to: url(for: photo), options: .atomic)
        } catch {
            // A save that fails silently loses someone's edit. There is no UI to reach from
            // here, but the failure at least lands somewhere findable. The filename stays
            // redacted by default — the log must not leak what the app promises not to.
            log.error("Failed to save edit for \(photo.lastPathComponent): \(error.localizedDescription, privacy: .public)")
        }
    }

    static func load(for photo: URL) -> SavedEdit? {
        let file = url(for: photo)
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            return try JSONDecoder().decode(SavedEdit.self, from: data)
        } catch {
            // Unreadable is not the same as absent. Answering nil for both let the caller treat a
            // frame as untouched and then remove or overwrite the file — someone's edit, gone
            // because a newer build wrote it or a field changed. Set it aside instead: the work
            // survives on disk, and the filmstrip stops claiming an edit that cannot be opened.
            log.error("Edit for \(photo.lastPathComponent) would not decode, set aside: \(String(describing: error), privacy: .public)")
            setAside(file)
            return nil
        }
    }

    /// Move a file that would not decode out of the way without destroying it.
    static func setAside(_ file: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        try? FileManager.default.moveItem(at: file,
                                          to: file.appendingPathExtension("unreadable-\(stamp)"))
    }

    static func remove(for photo: URL) {
        try? FileManager.default.removeItem(at: url(for: photo))
    }

    /// Which of these photos already have a saved edit — a cheap existence check per file, so the
    /// filmstrip can mark them without opening anything.
    static func edited(among photos: [URL]) -> Set<URL> {
        let fm = FileManager.default
        return Set(photos.filter { fm.fileExists(atPath: url(for: $0).path) })
    }
}

/// Keep it or lose it. Deliberately binary.
///
/// The temptation is five stars plus colour labels plus flags, and that is the documented mistake:
/// dozens of possible states per image is the enemy of speed, and speed is the whole point when a
/// shoot is too big to hold in your head. A first pass wants one decision with no thinking in it.
enum PhotoFlag: String, Codable, Sendable {
    case keep, reject
}

/// Which frames a photographer has decided about, stored beside the edits.
///
/// Kept out of the photo folder for the same reason edits are — Kelvin never writes next to
/// someone's originals — and keyed by resolved path so moving the app or reopening a folder
/// finds the same decisions.
@MainActor
enum FlagStore {
    private static var url: URL { EditStore.directory.appendingPathComponent("flags.json") }

    private static var cache: [String: PhotoFlag] = load()

    private static func load() -> [String: PhotoFlag] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([String: PhotoFlag].self, from: data) else {
            // The next toggle persists the whole table; starting it empty over a file that would
            // not decode would replace every decision with one. Keep the old file beside it.
            EditStore.setAside(url)
            return [:]
        }
        return decoded
    }

    private static func persist() {
        do {
            try FileManager.default.createDirectory(at: EditStore.directory,
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(cache).write(to: url, options: .atomic)
        } catch {
            Logger(subsystem: Branding.bundleIdentifier, category: "FlagStore")
                .error("Failed to save keep/reject flags: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func flag(for photo: URL) -> PhotoFlag? {
        cache[photo.standardizedFileURL.path]
    }

    /// Setting the flag it already has clears it — the same key both flags and unflags, so a
    /// mistaken keystroke is undone by repeating it rather than by finding a different one.
    static func toggle(_ flag: PhotoFlag, for photo: URL) {
        let key = photo.standardizedFileURL.path
        cache[key] = (cache[key] == flag) ? nil : flag
        persist()
    }

    static func clear(for photo: URL) {
        cache.removeValue(forKey: photo.standardizedFileURL.path)
        persist()
    }

    static func flags(among photos: [URL]) -> [URL: PhotoFlag] {
        var out: [URL: PhotoFlag] = [:]
        for photo in photos {
            if let f = cache[photo.standardizedFileURL.path] { out[photo] = f }
        }
        return out
    }
}
