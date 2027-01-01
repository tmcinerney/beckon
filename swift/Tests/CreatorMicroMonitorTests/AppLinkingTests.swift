import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class AppLinkingTests: XCTestCase {
    private let first = LayerPosition(profile: 0, layer: 1)
    private let second = LayerPosition(profile: 0, layer: 2)
    private let editor = "example.test.editor"
    private let browser = "example.test.browser"
    private let actions = Data(#"{"smartActions":{}}"#.utf8)

    private func application(_ id: Int, _ bundle: String, name: String = "Saved app", path: String = "") -> [String: Any] {
        ["id": id, "process": bundle, "name": name, "path": path]
    }

    private func layer(_ name: String, storedID: Int, linked id: Any? = nil,
                       keys: [String] = [], controls: [String: Any] = [:]) -> [String: Any] {
        let codes = keys + Array(repeating: "KC_NONE", count: 13 - keys.count)
        var layout = controls
        layout["keymap"] = [Array(codes[0..<2]), Array(codes[2..<6]), Array(codes[6..<10]), Array(codes[10..<13])]
        var layer: [String: Any] = [
            "id": storedID,
            "name": name,
            "layout": layout,
        ]
        layer["linkedAppId"] = id
        return layer
    }

    private func keymap(_ applications: Any?, profiles: [[[String: Any]]]) throws -> Data {
        var keymap: [String: Any] = [
            "profiles": profiles.enumerated().map { ["id": $0.offset + 50, "layers": $0.element] }
        ]
        keymap["linkedApps"] = applications
        return try JSONSerialization.data(withJSONObject: keymap, options: .sortedKeys)
    }

    private func layout(_ applications: Any?, profiles: [[[String: Any]]]) throws -> InputLayout {
        try InputLayout(keymap: keymap(applications, profiles: profiles), actions: actions)
    }

    func testZeroAndNonSequentialIDsResolveUsingCurrentLayerPositions() throws {
        let a = layer("Renamed layer", storedID: 20, linked: 0)
        let b = layer("Alternate layer", storedID: 50, linked: 75)
        let original = try layout(
            [application(75, browser), application(0, editor, name: "Renamed app")],
            profiles: [[a, b]])
        XCTAssertEqual(original.linkedLayer(forBundleID: editor, path: nil, profile: 0), first)
        XCTAssertEqual(original.linkedLayer(forBundleID: browser, path: "/Applications/B.app", profile: 0), second)
        XCTAssertEqual(original.linkedApplicationName(at: first), "Renamed app")
        XCTAssertEqual(original[first]?.name, "Renamed layer")
        XCTAssertNil(original.linkedLayer(forBundleID: "Renamed app", path: nil, profile: 0))
        XCTAssertNil(original.linkedLayer(forBundleID: editor.uppercased(), path: nil, profile: 0))

        let reordered = try layout([application(0, editor), application(75, browser)], profiles: [[b, a]])
        XCTAssertEqual(reordered.linkedLayer(forBundleID: editor, path: nil, profile: 0), second)
        XCTAssertEqual(reordered.linkedLayer(forBundleID: browser, path: nil, profile: 0), first)
    }

    func testPathConstraintsCanDistinguishSavedCopies() throws {
        let applicationPath = "/Applications/Editor.app"
        let otherPath = "/Test/Editor.app"
        let a = layer("First", storedID: 1, linked: 0)
        let b = layer("Second", storedID: 2, linked: 1)
        let exact = try layout([application(0, editor, path: applicationPath),
                                application(1, editor, path: otherPath)], profiles: [[a, b]])
        XCTAssertEqual(exact.linkedLayer(forBundleID: editor, path: applicationPath, profile: 0), first)
        XCTAssertEqual(exact.linkedLayer(forBundleID: editor, path: otherPath, profile: 0), second)
        XCTAssertNil(exact.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertNil(exact.linkedLayer(forBundleID: editor, path: "", profile: 0))
        XCTAssertNil(exact.linkedLayer(forBundleID: editor, path: applicationPath.lowercased(), profile: 0))
        XCTAssertNil(exact.linkedLayer(forBundleID: editor, path: "/Applications/Other.app", profile: 0))

        let overlap = try layout([application(0, editor), application(1, editor, path: otherPath)],
                                 profiles: [[a, b]])
        XCTAssertNil(overlap.linkedLayer(forBundleID: editor, path: otherPath, profile: 0))
        XCTAssertNil(overlap.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertEqual(overlap.linkedLayer(forBundleID: editor, path: applicationPath, profile: 0), first)
    }

    func testConflictingIdentitiesAndLinksStayInert() throws {
        let a = layer("First", storedID: 5, linked: 0)
        let b = layer("Second", storedID: 6, linked: 1)
        let repeatedBundle = try layout([application(0, editor), application(1, editor)], profiles: [[a, b]])
        XCTAssertNil(repeatedBundle.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertNil(repeatedBundle.linkedApplicationName(at: first))

        let repeatedID = try layout([application(0, editor), application(0, browser)], profiles: [[a, b]])
        XCTAssertNil(repeatedID.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertNil(repeatedID.linkedLayer(forBundleID: browser, path: nil, profile: 0))
        XCTAssertNil(repeatedID.linkedApplicationName(at: first))

        let repeatedLayer = try layout([application(0, editor)], profiles: [[a, a]])
        XCTAssertNil(repeatedLayer.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertNil(repeatedLayer.linkedApplicationName(at: second))

        let missingBundle = try layout([application(0, "")], profiles: [[a]])
        XCTAssertNil(missingBundle.linkedLayer(forBundleID: "", path: nil, profile: 0))
        XCTAssertNil(missingBundle.linkedApplicationName(at: first))
    }

    func testMissingAndForeignProfileLinksStayInert() throws {
        let a = layer("Editor", storedID: 20, linked: 0)
        let missing = layer("Dangling", storedID: 50, linked: 4)
        let map = try layout([application(0, editor), application(1, browser)], profiles: [[missing], [a]])
        XCTAssertNil(map.linkedLayer(forBundleID: editor, path: nil, profile: 0))
        XCTAssertNil(map.linkedLayer(forBundleID: editor, path: nil, profile: -1))
        XCTAssertNil(map.linkedLayer(forBundleID: editor, path: nil, profile: 2))
        XCTAssertNil(map.linkedLayer(forBundleID: browser, path: nil, profile: 1))
        XCTAssertNil(map.linkedApplicationName(at: first))
        XCTAssertNil(map.linkedApplicationName(at: LayerPosition(profile: 0, layer: 0)))
        XCTAssertNil(map.linkedApplicationName(at: LayerPosition(profile: 2, layer: 1)))
        XCTAssertEqual(map.linkedLayer(forBundleID: editor, path: nil, profile: 1),
                       LayerPosition(profile: 1, layer: 1))

        let both = try layout([application(0, editor)], profiles: [[a], [missing, a]])
        XCTAssertEqual(both.linkedLayer(forBundleID: editor, path: nil, profile: 0), first)
        XCTAssertEqual(both.linkedLayer(forBundleID: editor, path: nil, profile: 1),
                       LayerPosition(profile: 1, layer: 2))
    }

    func testAbsentOrBrokenAppMetadataKeepsSavedBindingsAvailable() throws {
        let a = layer("First", storedID: 5, linked: 0)
        let badEntry = ["id": 0, "process": editor, "name": "Bad path", "path": 5] as [String: Any]
        for applications in [nil, NSNull(), [:], [application(0, editor), badEntry]] as [Any?] {
            let map = try layout(applications, profiles: [[a]])
            XCTAssertEqual(map[first]?.keys.count, 13)
            XCTAssertNil(map.linkedLayer(forBundleID: editor, path: nil, profile: 0))
            XCTAssertNil(map.linkedApplicationName(at: first))
        }

        for malformedID in [nil, NSNull(), "0", true] as [Any?] {
            let b = layer("Second", storedID: 6, linked: malformedID)
            let map = try layout([application(0, editor)], profiles: [[a, b]])
            XCTAssertEqual(map[second]?.keys.count, 13)
            XCTAssertNil(map.linkedApplicationName(at: second))
            if malformedID is String || malformedID is Bool {
                XCTAssertNil(map.linkedLayer(forBundleID: editor, path: nil, profile: 0))
                XCTAssertEqual(map.linkDiagnostics, [.invalidReference(second)])
            } else {
                XCTAssertEqual(map.linkedLayer(forBundleID: editor, path: nil, profile: 0), first)
                XCTAssertTrue(map.linkDiagnostics.isEmpty)
            }
        }
    }

    func testRevisionChangesWithEitherDocumentAndFramesTheirBoundary() throws {
        let map = try keymap(nil, profiles: [[layer("First", storedID: 9)]])
        let whitespace = Data("\n".utf8)
        let original = try InputLayout(keymap: map, actions: actions)
        XCTAssertEqual(original.revision.count, 64)
        XCTAssertEqual(try InputLayout(keymap: map, actions: actions).revision, original.revision)
        let changedMap = try InputLayout(keymap: map + whitespace, actions: actions)
        let changedActions = try InputLayout(keymap: map, actions: whitespace + actions)
        XCTAssertNotEqual(changedMap.revision, original.revision)
        XCTAssertNotEqual(changedActions.revision, original.revision)
        XCTAssertNotEqual(changedMap.revision, changedActions.revision)
    }

    func testGridRouteCollisionsIncludeEveryEncoderTurnAndPress() throws {
        let turns = ["KV_OAI_AG01", "KC_NONE", "KV_OAI_AG02"]
        let keys = ["KV_OAI_AG01", "KV_OAI_AG02", "KV_OAI_AG03", "KV_OAI_AG04"]
        let a = layer("First", storedID: 10, keys: keys,
                      controls: ["encoders": [turns, ["KV_OAI_AG03"]]])
        let map = try layout(nil, profiles: [[a]])
        let pad = try XCTUnwrap(map[first])
        XCTAssertNil(pad.key(for: "KV_OAI_AG01"))
        XCTAssertNil(pad.key(for: "KV_OAI_AG02"))
        XCTAssertNil(pad.key(for: "KV_OAI_AG03"))
        XCTAssertEqual(pad.key(for: "KV_OAI_AG04"), 4)
        XCTAssertEqual(pad.dial, "Vendor key · KC_NONE · Vendor key")
    }

    func testNestedControlRoutesBlockGridAttributionAndMetadataStaysInert() throws {
        let keys = ["SA_1", "KV_OAI_AG01", "KV_OAI_AG02", "KV_OAI_AG03", "KV_OAI_AG04"]
        let a = layer("First", storedID: 10, keys: keys, controls: [
            "encoders": [[["KV_OAI_AG01"]], NSNull()],
            "joystick": [
                "type": "KV_OAI_AG04",
                "sectors": [
                    ["left": ["keycode": "SA_1"], "label": "KV_OAI_AG02"],
                    ["mapping": ["code": "KV_OAI_AG03"], "command": ["code": "KV_OAI_AG02"]],
                ],
            ],
            "metadata": ["mapping": "KV_OAI_AG02"],
        ])
        let map = try InputLayout(keymap: keymap(nil, profiles: [[a]]),
                                  actions: Data(#"{"smartActions":{"SA_1":{"type":"API","payload":{"id":"local.example"}}}}"#.utf8))
        let pad = try XCTUnwrap(map[first])
        XCTAssertNil(pad.key(for: "SA_1"))
        XCTAssertNil(pad.key(for: "KV_OAI_AG01"))
        XCTAssertNil(pad.key(for: "KV_OAI_AG03"))
        XCTAssertEqual(pad.key(for: "KV_OAI_AG02"), 3)
        XCTAssertEqual(pad.key(for: "KV_OAI_AG04"), 5)
    }

    func testRadialSectorShortKeyBlocksGridAttributionEvenWithUnreadableAngles() throws {
        let a = layer("Custom", storedID: 10, keys: ["SA_1", "KV_OAI_AG01", "KV_OAI_AG02"],
                      controls: ["joystick": ["type": "RADIAL", "sectors": [
                        ["k": "SA_1", "a1": 0.875, "a2": 0.125],
                        ["k": "KV_OAI_AG01", "a1": "unknown", "a2": 0.875],
                        ["label": "KV_OAI_AG02"],
                      ]]])
        let map = try InputLayout(keymap: keymap(nil, profiles: [[a]]),
                                  actions: Data(#"{"smartActions":{"SA_1":{"type":"API","payload":{"id":"local.example"}}}}"#.utf8))
        let pad = try XCTUnwrap(map[first])
        XCTAssertNil(pad.key(for: "SA_1"))
        XCTAssertNil(pad.key(for: "KV_OAI_AG01"))
        XCTAssertEqual(pad.key(for: "KV_OAI_AG02"), 3)
    }

    func testRadialMenuPreservesAnglesOrderingAndUnreadableRows() throws {
        let radial: [Any] = [
            ["k": "SA_1", "a1": 0.875, "a2": 0.125],
            ["k": "KC_UP", "a1": 0.125, "a2": 0.375],
            ["k": "KC_NONE", "a1": 1.1, "a2": 0.875],
            NSNull(),
            ["k": "KI_X", "a1": 0.45, "a2": 0.75],
        ]
        let custom = layer("Drawing", storedID: 2, controls: [
            "joystick": ["type": "RADIAL", "sectors": radial],
        ])
        let vendor = layer("Remote", storedID: 4, controls: [
            "joystick": ["type": "VENDOR", "sectors": radial],
        ])
        let map = try InputLayout(keymap: keymap(nil, profiles: [[custom, vendor]]),
                                  actions: Data(#"{"smartActions":{"SA_1":{"type":"API","name":"Zoom","payload":{"id":"local.zoom"}}}}"#.utf8))
        let sectors = try XCTUnwrap(map[first]?.sectors)
        XCTAssertEqual(sectors.count, 5)
        XCTAssertEqual(sectors[0].binding?.name, "Zoom")
        XCTAssertEqual(sectors[0].binding?.route, "SA_1")
        XCTAssertEqual(sectors[0].arc?.center, 0)
        XCTAssertEqual(sectors[0].arc?.extent, 0.25)
        XCTAssertEqual(sectors[1].arc?.center, 0.25)
        XCTAssertNil(sectors[2].arc)
        XCTAssertEqual(sectors[2].binding?.code, "KC_NONE")
        XCTAssertNil(sectors[3].binding)
        XCTAssertNil(sectors[3].arc)
        XCTAssertEqual(try XCTUnwrap(sectors[4].arc).extent, 0.3, accuracy: 1e-8)
        XCTAssertEqual(map[second]?.sectors, [])
    }

    func testJoystickDegenerateSectorsDoNotBecomeFullCircles() {
        XCTAssertNil(JoystickSector.Arc(start: 0.125, end: 0.125))
        XCTAssertNil(JoystickSector.Arc(start: 1, end: 0))
        XCTAssertNil(JoystickSector.Arc(start: .nan, end: 0))
        XCTAssertNil(JoystickSector.Arc(start: 0, end: .infinity))
        XCTAssertEqual(JoystickSector.Arc(start: 1, end: 0.5)?.center, 0.25)
        XCTAssertEqual(JoystickSector.Arc(start: 0, end: 1)?.extent, 1)
    }

    func testMalformedOptionalControlsLeaveGridBindingsAvailable() throws {
        let a = layer("First", storedID: 10, keys: ["KV_OAI_AG01"],
                      controls: ["encoders": true, "joystick": ["type": 7, "sectors": NSNull()]])
        let map = try layout(nil, profiles: [[a]])
        let pad = try XCTUnwrap(map[first])
        XCTAssertEqual(pad.key(for: "KV_OAI_AG01"), 1)
        XCTAssertEqual(pad.dial, "No saved assignments")
        XCTAssertEqual(pad.stick, "No saved mode")
    }
}
