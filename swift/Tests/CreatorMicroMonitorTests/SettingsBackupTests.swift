import Darwin
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class SettingsBackupTests: XCTestCase {
    func testLegacyBackupKeepsOriginalRexFieldsAndRestoresOnlyTheDraft() throws {
        try withDirectory { root in
            let layout = try Fixture.layout()
            var prior = PadPreferences.initial
            prior.setFollowing(true, layout: layout)
            XCTAssertTrue(prior.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let saved = try store.save(.initial, replacing: store.load())
            let backup = root.appendingPathComponent("backup.json")

            try SettingsBackup.export(prior, to: backup, protecting: store.url)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any])
            XCTAssertEqual(Set(document.keys), ["version", "wideCaps", "followApplications", "layoutRevision", "rexBindings"])
            XCTAssertEqual(try PadPreferenceDocument.decode(Data(contentsOf: backup)), prior)
            let mode = try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)

            var draft = saved.preferences
            let restore = try SettingsBackup.prepareRestore(from: backup, replacing: draft, layout: layout)
            XCTAssertEqual(restore.changes.addedPins, 1)
            XCTAssertEqual(restore.changes.profileCount, 1)
            XCTAssertEqual(restore.changes.layerCount, 1)
            XCTAssertTrue(restore.changes.changesAppLinking)
            draft = try restore.replacement(for: draft, layout: layout)
            XCTAssertEqual(draft, prior)
            XCTAssertEqual(try store.load(), saved)
        }
    }

    func testRestoreRejectsStaleBindingsAndRechecksDraftAndLayoutAfterReview() throws {
        try withDirectory { root in
            let layout = try Fixture.layout()
            let stale = try Fixture.layout(shared: true)
            var preferences = PadPreferences.initial
            XCTAssertTrue(preferences.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
            let backup = root.appendingPathComponent("backup.json")
            try SettingsBackup.export(preferences, to: backup, protecting: root.appendingPathComponent("pad-layout.json"))
            for unsafe in [stale, nil] {
                XCTAssertThrowsError(try SettingsBackup.prepareRestore(from: backup, replacing: .initial, layout: unsafe)) {
                    XCTAssertEqual($0 as? SettingsBackup.Problem, .layoutChanged)
                }
            }
            let review = try SettingsBackup.prepareRestore(from: backup, replacing: .initial, layout: layout)
            XCTAssertThrowsError(try review.replacement(for: .initial, layout: stale)) {
                XCTAssertEqual($0 as? SettingsBackup.Problem, .draftChanged)
            }
            XCTAssertThrowsError(try review.replacement(for: PadPreferences(), layout: layout)) {
                XCTAssertEqual($0 as? SettingsBackup.Problem, .draftChanged)
            }
            XCTAssertEqual(try review.replacement(for: .initial, layout: layout), preferences)
        }
    }

    func testRestoreCountsRemovedAndChangedPinsAcrossTheirScope() throws {
        try withDirectory { root in
            let layout = try Fixture.layout()
            var original = PadPreferences.initial
            XCTAssertTrue(original.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
            XCTAssertTrue(original.bind(PinnedFixture.one.reference, to: PinnedFixture.otherLayer, in: layout))
            var updated = PadPreferences()
            XCTAssertTrue(updated.bind(PinnedFixture.two.reference, to: PinnedFixture.first, in: layout))
            updated.setGlow(.dim, for: .bluetooth, layout: layout)
            let backup = root.appendingPathComponent("backup.json")
            try SettingsBackup.export(updated, to: backup, protecting: root.appendingPathComponent("pad-layout.json"))
            let restore = try SettingsBackup.prepareRestore(from: backup, replacing: original, layout: layout)
            XCTAssertEqual(restore.changes.addedPins, 0)
            XCTAssertEqual(restore.changes.removedPins, 1)
            XCTAssertEqual(restore.changes.changedPins, 1)
            XCTAssertEqual(restore.changes.layerCount, 2)
            XCTAssertTrue(restore.changes.changesWideCaps)
            XCTAssertTrue(restore.changes.changesLighting)
        }
    }

    func testExportCannotReplaceAnExistingFileOrFollowOutputLinks() throws {
        try withDirectory { root in
            let active = root.appendingPathComponent("pad-layout.json")
            XCTAssertThrowsError(try SettingsBackup.export(.initial, to: active, protecting: active)) {
                XCTAssertEqual($0 as? SettingsBackup.Problem, .location)
            }
            let saved = root.appendingPathComponent("existing.json")
            let old = Data("existing".utf8)
            try old.write(to: saved)
            XCTAssertThrowsError(try SettingsBackup.export(.initial, to: saved, protecting: active)) {
                XCTAssertEqual($0 as? SettingsBackup.Problem, .occupied)
            }
            XCTAssertEqual(try Data(contentsOf: saved), old)

            let dest = root.appendingPathComponent("dest.json")
            let link = root.appendingPathComponent("link.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dest)
            XCTAssertThrowsError(try SettingsBackup.export(.initial, to: link, protecting: active))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
            let elsewhere = root.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
            let directoryLink = root.appendingPathComponent("shortcut")
            try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: elsewhere)
            XCTAssertThrowsError(try SettingsBackup.export(.initial, to: directoryLink.appendingPathComponent("out.json"),
                                                            protecting: active))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        }
    }

    func testRestoreReadsOnlyBoundedRegularFilesAndUsesStrictExistingCodec() throws {
        try withDirectory { root in
            let file = root.appendingPathComponent("backup.json")
            let malformed = Data(#"{"version":1,"version":1,"wideCaps":[],"followApplications":false}"#.utf8)
            try malformed.write(to: file)
            XCTAssertThrowsError(try SettingsBackup.prepareRestore(from: file, replacing: .initial, layout: nil))
            try Data(repeating: 0x20, count: 256 * 1024 + 1).write(to: file)
            XCTAssertThrowsError(try SettingsBackup.prepareRestore(from: file, replacing: .initial, layout: nil)) {
                XCTAssertEqual($0 as? SettingsBackup.Problem, .tooLarge)
            }
            let target = root.appendingPathComponent("valid.json")
            try SettingsBackup.export(.initial, to: target, protecting: file)
            let link = root.appendingPathComponent("alias.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let fifo = root.appendingPathComponent("pipe.json")
            XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
            for special in [link, fifo, root] {
                XCTAssertThrowsError(try SettingsBackup.prepareRestore(from: special, replacing: .initial, layout: nil)) {
                    XCTAssertEqual($0 as? SettingsBackup.Problem, .regularFile)
                }
            }
            let offline = try SettingsBackup.prepareRestore(from: target, replacing: PadPreferences(), layout: nil)
            XCTAssertEqual(try offline.replacement(for: PadPreferences(), layout: nil), .initial)
        }
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let physicalPath = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physicalPath) }
        let directory = URL(fileURLWithPath: String(cString: physicalPath), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
