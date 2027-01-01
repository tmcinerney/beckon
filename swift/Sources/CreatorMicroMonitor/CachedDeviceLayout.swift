import Darwin
import Foundation

/// Validate the source files before attributing a contact, without decoding
/// multi-megabyte JSON on each input event. Selections additionally re-read
/// the content and device identity away from the event queue.
struct CachedDeviceLayout: Sendable {
    let layout: InputLayout
    private let root: URL
    private let device: PadDevice
    private let membership: EntryRevision
    private let directory: URL
    private let directoryID: EntryIdentity
    private let files: [EntryRevision]

    init(root: URL, device: PadDevice) throws {
        self.root = root
        self.device = device
        membership = try Self.directoryStamp(root)
        directory = try InputCache.directory(in: root, serial: device.serial, product: device.product)
        directoryID = try Self.directoryStamp(directory).identity
        files = try Self.revisions(in: directory)
        layout = try InputCache.load(in: directory)
        guard current else { throw InputLayout.Problem.changed }
    }

    var current: Bool {
        guard let stamp = try? Self.directoryStamp(root), stamp.identity == membership.identity,
              (try? Self.directoryStamp(directory).identity) == directoryID,
              (try? Self.revisions(in: directory)) == files else { return false }
        if stamp == membership { return true }
        // Another device may have been saved. Only an ambiguous or changed match is stale.
        return (try? InputCache.directory(in: root, serial: device.serial, product: device.product)) == directory
    }

    private static func directoryStamp(_ url: URL) throws -> EntryRevision {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw InputLayout.Problem.invalid
        }
        return EntryRevision(info)
    }

    private static func revisions(in directory: URL) throws -> [EntryRevision] {
        try ["keymap.json", "smart_actions.json"].map { name in
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { throw InputLayout.Problem.invalid }
            return EntryRevision(info)
        }
    }
}
