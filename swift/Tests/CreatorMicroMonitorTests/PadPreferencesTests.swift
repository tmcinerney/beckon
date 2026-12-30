import Darwin
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class PadPreferencesTests: XCTestCase {
    func testAnIndependentLayerToAppPreferenceSurvivesSavingWithoutFollowingTheFrontApp() throws {
        let layout = try Fixture.layout()
        let data = Data("""
            {"version":1,"wideCaps":[[11,12]],"followApplications":false,
             "focusLinkedApplications":true,"layoutRevision":"\(layout.revision)"}
            """.utf8)
        let value = try PadPreferenceDocument.decode(data)
        XCTAssertTrue(value.hasLayerSettings)
        XCTAssertFalse(value.followApplications)
        XCTAssertFalse(value.needsReview(for: layout))
        XCTAssertTrue(value.needsReview(for: try Fixture.layout(shared: true)))
        let encoded = try JSONEncoder().encode(PadPreferenceDocument(value))
        XCTAssertEqual(try PadPreferenceDocument.decode(encoded), value)
    }

    func testLayerFocusDelayReadsVersionOneSettingsAndRejectsInvalidOrDuplicateValues() throws {
        let old = try PadPreferenceDocument.decode(Data(document().utf8))
        XCTAssertEqual(old.layerFocusDelay, .standard)
        for delay in LayerFocusDelay.allCases {
            var preferences = old
            preferences.layerFocusDelay = delay
            let encoded = try JSONEncoder().encode(PadPreferenceDocument(preferences))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(object["version"] as? Int, 1)
            XCTAssertEqual(object["layerFocusDelay"] as? String, delay == .standard ? nil : delay.rawValue)
            XCTAssertEqual(try PadPreferenceDocument.decode(encoded), preferences)
        }
        for extra in [#", "layerFocusDelay":"unknown""#, #", "layerFocusDelay":null"#,
                      #", "layerFocusDelay":250"#, #", "layerFocusDelay":"quick","layerFocusDelay":"relaxed""#] {
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(document(extra: extra).utf8)), extra)
        }
    }

    func testLoadIsReadOnlyAndDistinguishesMissingFromSavedEmpty() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
            let missing = try store.load()
            XCTAssertEqual(missing.preferences, PadPreferences())
            XCTAssertFalse(missing.exists)
            XCTAssertFalse(missing.isReadOnly)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])

            let explicitlyEmpty = try store.save(PadPreferences(), replacing: missing)
            XCTAssertTrue(explicitlyEmpty.exists)
            let empty = try store.load()
            XCTAssertTrue(empty.exists)
            XCTAssertEqual(empty.preferences, missing.preferences)
        }
    }

    func testSortedJSONRoundTripAndPrivateAtomicReplacement() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
            var preferences = PadPreferences()
            preferences.wideCaps = [KeyPair(11, 12)!, KeyPair(2, 5)!]
            preferences.layoutRevision = "saved/layout: \"revision\""
            preferences.followApplications = true
            let saved = try store.save(preferences, replacing: store.load())
            XCTAssertTrue(saved.exists)
            XCTAssertEqual(saved.preferences, preferences)
            XCTAssertEqual(try store.load().preferences, preferences)

            let bytes = try Data(contentsOf: store.url)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(object["version"] as? Int, 1)
            XCTAssertEqual(object["wideCaps"] as? [[Int]], [[11, 12], [2, 5]])
            let fields = ["followApplications", "layoutRevision", "version", "wideCaps"]
            XCTAssertEqual(Set(object.keys), Set(fields))
            let json = String(decoding: bytes, as: UTF8.self)
            let indices = try fields.map { try XCTUnwrap(json.range(of: $0)).lowerBound }
            XCTAssertEqual(indices, indices.sorted())
            XCTAssertTrue(json.hasSuffix("\n"))

            var changed = preferences
            changed.followApplications = false
            XCTAssertEqual(try store.save(changed, replacing: saved).preferences, changed)
            XCTAssertEqual(try store.load().preferences, changed)
            let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path),
                           [store.url.lastPathComponent])
        }
    }

    func testSplittingWideCapsPersistsWithoutAnInputLayoutRevision() throws {
        try withTemporaryDirectory { root in
            let url = root.appendingPathComponent("pad-layout.json")
            let store = PadPreferenceStore(url: url)
            var wide = PadPreferences()
            wide.wideCaps = [KeyPair(11, 12)!]
            let wideSnapshot = try store.save(wide, replacing: store.load())
            XCTAssertEqual(try store.load().preferences, wide)

            _ = try store.save(PadPreferences(), replacing: wideSnapshot)
            let split = try PadPreferenceStore(url: url).load()
            XCTAssertTrue(split.exists)
            XCTAssertEqual(split.preferences, PadPreferences())
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual(object["wideCaps"] as? [[Int]], [])
            XCTAssertNil(object["layoutRevision"])
        }
    }

    func testRejectsOverlappingWideCapsAndMissingFollowRevisionBeforeCreatingAFile() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
            let current = try store.load()
            for malformed in [[KeyPair(11, 12)!, KeyPair(12, 11)!], [KeyPair(11, 12)!, KeyPair(12, 13)!]] {
                var edited = PadPreferences()
                edited.wideCaps = malformed
                XCTAssertThrowsError(try store.save(edited, replacing: current), "\(malformed)")
            }

            var edited = PadPreferences()
            edited.followApplications = true
            XCTAssertThrowsError(try store.save(edited, replacing: current))
            edited.layoutRevision = "  "
            XCTAssertThrowsError(try store.save(edited, replacing: current))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }

    func testDoesNotReplaceAnInvalidOrUnsupportedDocument() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let missing = try store.load()
            let badDocuments = [
                "{",
                document(version: 2),
                document(caps: "[[0,1]]"),
                document(caps: "[[13,14]]"),
                document(caps: "[[1]]"),
                document(caps: "[[1,2,3]]"),
                document(caps: "[[2,2]]"),
                document(caps: "[[2,3]]"),
                document(caps: "[[\"11\",12]]"),
                document(caps: "[[11,13]]"),
                document(caps: "[[11,12],[12,13]]"),
                document(follow: true),
                document(follow: true, layoutRevision: "  "),
                document(extra: ",\"joins\":[]"),
                document(extra: ",\"futureSetting\":1"),
                document(extra: ",\"wideCaps\":[[11,12]]"),
            ]
            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]
            for invalid in badDocuments {
                try write(invalid, to: store.url)
                XCTAssertThrowsError(try store.load(), invalid)
                XCTAssertThrowsError(try store.save(edited, replacing: missing), invalid)
                XCTAssertEqual(try String(contentsOf: store.url, encoding: .utf8), invalid)
            }
        }
    }

    func testRejectsStaleSnapshotsFromAnExternalWriteOrFromAnotherStore() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let other = PadPreferenceStore(url: root.appendingPathComponent("other.json"))
            let missing = try store.load()
            let external = document(caps: "[[12,13]]")
            try write(external, to: store.url)
            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]

            XCTAssertThrowsError(try other.save(edited, replacing: missing)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
            XCTAssertThrowsError(try store.save(edited, replacing: missing)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }

            let present = try store.load()
            try write(external + "\n", to: store.url)
            XCTAssertThrowsError(try store.save(edited, replacing: present)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
            XCTAssertEqual(try String(contentsOf: store.url, encoding: .utf8), external + "\n")
            try FileManager.default.removeItem(at: store.url)
            XCTAssertThrowsError(try store.save(edited, replacing: present)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
        }
    }

    func testConcurrentSavesFromOneSnapshotKeepTheFirstCommit() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
        let original = try store.save(PadPreferences(), replacing: store.load())
        let saves = [KeyPair(11, 12)!, KeyPair(12, 13)!].map { pair in
            Task.detached {
                var edited = PadPreferences()
                edited.wideCaps = [pair]
                return Result { try store.save(edited, replacing: original) }
            }
        }
        let results = await [saves[0].value, saves[1].value]
        let committed = results.compactMap { try? $0.get() }
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(try store.load().preferences, committed.first?.preferences)
        let conflicts = results.compactMap { result -> PadPreferenceStore.Problem? in
            guard case .failure(let error) = result else { return nil }
            return error as? PadPreferenceStore.Problem
        }
        XCTAssertEqual(conflicts, [.changed])
    }

    func testReadsManagedDocumentsAndProtectsBothLinkAndTarget() throws {
        try withTemporaryDirectory { root in
            let manager = FileManager.default
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let missing = try store.load()
            let source = root.appendingPathComponent("dotfiles.json")
            let external = document(caps: "[[12,13]]")
            try write(external, to: source)
            try manager.createSymbolicLink(at: store.url, withDestinationURL: source)
            let linked = try store.load()
            XCTAssertTrue(linked.isReadOnly)
            XCTAssertTrue(linked.exists)
            XCTAssertEqual(linked.preferences.wideCaps, [KeyPair(12, 13)!])

            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]
            for snapshot in [missing, linked] {
                XCTAssertThrowsError(try store.save(edited, replacing: snapshot)) { error in
                    XCTAssertEqual(error as? PadPreferenceStore.Problem, .managed)
                }
            }
            XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: store.url.path), source.path)
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), external)

            try manager.removeItem(at: store.url)
            try manager.linkItem(at: source, to: store.url)
            let hardLink = try store.load()
            XCTAssertTrue(hardLink.isReadOnly)
            XCTAssertThrowsError(try store.save(edited, replacing: hardLink)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .managed)
            }
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), external)
        }
    }

    func testReadOnlyDotfileInWritableDirectoryCannotBeReplaced() throws {
        try withTemporaryDirectory { root in
            let manager = FileManager.default
            let store = PadPreferenceStore(url: root.appendingPathComponent(".pad-layout.json"))
            let external = document(caps: "[[12,13]]")
            try write(external, to: store.url)
            let writable = try store.load()
            XCTAssertFalse(writable.isReadOnly)

            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: store.url.path)
            let managed = try store.load()
            XCTAssertTrue(managed.exists)
            XCTAssertTrue(managed.isReadOnly)
            XCTAssertEqual(managed.preferences, writable.preferences)

            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]
            for snapshot in [managed, writable] {
                XCTAssertThrowsError(try store.save(edited, replacing: snapshot)) { error in
                    XCTAssertEqual(error as? PadPreferenceStore.Problem, .managed)
                }
            }
            XCTAssertEqual(try String(contentsOf: store.url, encoding: .utf8), external)
            let attributes = try manager.attributesOfItem(atPath: store.url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o444)
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [".pad-layout.json"])
        }
    }

    func testPermissionChangeInvalidatesSnapshotEvenWhenFileIsStillWritable() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let original = try store.save(PadPreferences(), replacing: store.load())
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: store.url.path)
            XCTAssertFalse(try store.load().isReadOnly)

            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]
            XCTAssertThrowsError(try store.save(edited, replacing: original)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
            XCTAssertEqual(try store.load().preferences, original.preferences)
        }
    }

    func testIdenticalExternalReplacementInvalidatesSnapshot() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let original = try store.save(PadPreferences(), replacing: store.load())
            let bytes = try Data(contentsOf: store.url)
            let replacement = root.appendingPathComponent("external.json")
            try bytes.write(to: replacement)
            XCTAssertEqual(chmod(replacement.path, 0o600), 0)
            XCTAssertEqual(rename(replacement.path, store.url.path), 0)

            XCTAssertNotEqual(try store.load(), original)
            XCTAssertThrowsError(try store.save(.initial, replacing: original)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: store.url), bytes)
        }
    }

    func testReplacePolicyRequiresEffectiveOwnershipAndProtectsFileFlags() {
        var info = stat()
        info.st_nlink = 1
        info.st_uid = 1001
        info.st_mode = 0o644
        XCTAssertFalse(PadPreferenceStore.mayReplaceFile(info, effectiveUser: 1002))
        XCTAssertTrue(PadPreferenceStore.mayReplaceFile(info, effectiveUser: 1001))
        info.st_flags = UInt32(UF_NODUMP)
        XCTAssertFalse(PadPreferenceStore.mayReplaceFile(info, effectiveUser: 1001))
    }

    func testIdenticalFileMovedIntoReplacementDirectoryInvalidatesSnapshot() throws {
        try withTemporaryDirectory { root in
            let folder = root.appendingPathComponent("settings", isDirectory: true)
            let previous = root.appendingPathComponent("previous", isDirectory: true)
            let store = PadPreferenceStore(url: folder.appendingPathComponent("pad-layout.json"))
            let original = try store.save(PadPreferences(), replacing: store.load())
            try FileManager.default.moveItem(at: folder, to: previous)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.moveItem(at: previous.appendingPathComponent(store.url.lastPathComponent),
                                             to: store.url)
            XCTAssertNotEqual(try store.load(), original)
            XCTAssertThrowsError(try store.save(.initial, replacing: original)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .changed)
            }
        }
    }

    func testFileWithExplicitACLIsManaged() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            try write(document(), to: store.url)
            let configureACL = Process()
            configureACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
            configureACL.arguments = ["+a", "everyone allow read", store.url.path]
            try configureACL.run()
            configureACL.waitUntilExit()
            XCTAssertEqual(configureACL.terminationStatus, 0)

            let snapshot = try store.load()
            XCTAssertTrue(snapshot.isReadOnly)
            XCTAssertThrowsError(try store.save(.initial, replacing: snapshot)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .managed)
            }
            XCTAssertEqual(try String(contentsOf: store.url, encoding: .utf8), document())
        }
    }

    func testFileWithExtendedMetadataIsManaged() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            try write(document(), to: store.url)
            let metadata: [UInt8] = [42]
            XCTAssertEqual(setxattr(store.url.path, "com.beckon.fixture", metadata, metadata.count, 0, 0), 0)

            let snapshot = try store.load()
            XCTAssertTrue(snapshot.isReadOnly)
            XCTAssertThrowsError(try store.save(.initial, replacing: snapshot)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .managed)
            }
            XCTAssertEqual(getxattr(store.url.path, "com.beckon.fixture", nil, 0, 0, 0), 1)
        }
    }

    func testLoadEnforcesDocumentSizeIncludingTrailingWhitespace() throws {
        try withTemporaryDirectory { root in
            let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
            let limit = 256 * 1024
            let json = document()
            let padded = json + String(repeating: " ", count: limit - json.utf8.count)
            try write(padded, to: store.url)
            XCTAssertEqual(try store.load().preferences, PadPreferences())

            try write(padded + "\n", to: store.url)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .invalid("The document exceeds 256 KiB."))
            }

            let file = try FileHandle(forWritingTo: store.url)
            defer { try? file.close() }
            try file.truncate(atOffset: 8 * 1024 * 1024)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .invalid("The document exceeds 256 KiB."))
            }
        }
    }

    func testSaveRejectsOversizeEncodedJSONBeforeCreatingOrReplacingFile() throws {
        try withTemporaryDirectory { root in
            let manager = FileManager.default
            let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
            let missing = try store.load()
            var oversized = PadPreferences()
            oversized.layoutRevision = String(repeating: "\"", count: 128 * 1024)
            XCTAssertThrowsError(try store.save(oversized, replacing: missing)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .invalid("The document exceeds 256 KiB."))
            }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [])

            let saved = try store.save(PadPreferences(), replacing: store.load())
            let bytes = try Data(contentsOf: store.url)
            oversized.layoutRevision = String(repeating: "x", count: 256 * 1024 + 1)
            XCTAssertThrowsError(try store.save(oversized, replacing: saved)) { error in
                XCTAssertEqual(error as? PadPreferenceStore.Problem, .invalid("The document exceeds 256 KiB."))
            }
            XCTAssertEqual(try Data(contentsOf: store.url), bytes)
        }
    }

    func testReadsThroughLinkedDirectoryButCannotWriteEvenWhenDocumentIsMissing() throws {
        try withTemporaryDirectory { root in
            let manager = FileManager.default
            let target = root.appendingPathComponent("dotfiles")
            let parent = root.appendingPathComponent("beckon")
            try manager.createDirectory(at: target, withIntermediateDirectories: false)
            try manager.createSymbolicLink(at: parent, withDestinationURL: target)
            let store = PadPreferenceStore(url: parent.appendingPathComponent("pad-layout.json"))
            var edited = PadPreferences()
            edited.wideCaps = [KeyPair(11, 12)!]
            let missing = try store.load()
            XCTAssertTrue(missing.isReadOnly)
            XCTAssertFalse(missing.exists)
            XCTAssertThrowsError(try store.save(edited, replacing: missing))

            let source = target.appendingPathComponent("pad-layout.json")
            let external = document()
            try write(external, to: source)
            let linked = try store.load()
            XCTAssertTrue(linked.isReadOnly)
            XCTAssertTrue(linked.exists)
            XCTAssertThrowsError(try store.save(edited, replacing: linked))
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), external)
        }
    }

    private func withTemporaryDirectory(_ test: (URL) throws -> Void) throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pad-preferences-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func document(version: Int = 1, caps: String = "[]", follow: Bool = false,
                          layoutRevision: String? = nil, extra: String = "") -> String {
        let revision = layoutRevision.map { ",\"layoutRevision\":\"\($0)\"" } ?? ""
        return "{\"version\":\(version),\"wideCaps\":\(caps),\"followApplications\":\(follow)\(revision)\(extra)}"
    }

    private func write(_ document: String, to url: URL) throws {
        try Data(document.utf8).write(to: url)
    }
}
