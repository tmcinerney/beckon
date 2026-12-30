import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class SavedInputLayoutTests: XCTestCase {
    func testPathlessAndNullPathEntriesPreserveOtherLinks() throws {
        let map = Data("""
            {
                "linkedApps": [
                    {"id":0,"process":"example.pathless","name":"Pathless"},
                    {"id":1,"process":"example.null","name":"Null","path":null},
                    {"id":2,"process":"example.exact","name":"Exact","path":"/Applications/Exact.app"}
                ],
                "profiles":[{"layers":[
                    {"name":"A","linkedAppId":0,"layout":\(grid)},
                    {"name":"B","linkedAppId":1,"layout":\(grid)},
                    {"name":"C","linkedAppId":2,"layout":\(grid)}
                ]}]
            }
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Fixture.actions)
        XCTAssertEqual(layout.linkedLayer(forBundleID: "example.pathless", path: nil, profile: 0), Fixture.first)
        XCTAssertEqual(layout.linkedLayer(forBundleID: "example.null", path: "/Applications/Anywhere.app", profile: 0),
                       Fixture.second)
        let third = LayerPosition(profile: 0, layer: 3)
        XCTAssertEqual(layout.linkedLayer(forBundleID: "example.exact", path: "/Applications/Exact.app", profile: 0),
                       third)
        XCTAssertNil(layout.linkedLayer(forBundleID: "example.exact", path: nil, profile: 0))
        XCTAssertEqual(layout.linkedApplicationName(at: Fixture.first), "Pathless")
        XCTAssertEqual(layout.linkedApplicationName(at: Fixture.second), "Null")
        XCTAssertEqual(layout.linkedApplicationName(at: third), "Exact")
        XCTAssertTrue(layout.linkDiagnostics.isEmpty)
    }

    func testMalformedPathCannotHideAConflictingIdentity() throws {
        let map = Data("""
            {"linkedApps":[
                {"id":0,"process":"example.editor","name":"Editor"},
                {"id":1,"process":"example.editor","name":"Bad entry","path":42}
             ],"profiles":[{"layers":[{"name":"A","linkedAppId":0,"layout":\(grid)}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Fixture.actions)
        XCTAssertNotNil(layout[Fixture.first])
        XCTAssertNil(layout.linkedLayer(forBundleID: "example.editor", path: nil, profile: 0))
        XCTAssertNil(layout.linkedApplicationName(at: Fixture.first))
        XCTAssertEqual(layout.linkDiagnostics, [.invalidIdentityTable])
    }

    func testDiagnosticsReportAmbiguousIdentitiesAndLayerReferences() throws {
        let map = Data("""
            {"linkedApps":[
                {"id":0,"process":"example.editor","name":"Editor","path":""},
                {"id":1,"process":"example.editor","name":"Copy","path":"/Applications/Editor.app"},
                {"id":2,"process":"example.browser","name":"Browser"},
                {"id":2,"process":"example.mail","name":"Mail"},
                {"id":4,"process":"example.other","name":"Other"}
             ],"profiles":[{"layers":[
                {"name":"A","linkedAppId":0,"layout":\(grid)},
                {"name":"B","linkedAppId":0,"layout":\(grid)},
                {"name":"C","linkedAppId":3,"layout":\(grid)},
                {"name":"D","linkedAppId":4,"layout":\(grid)}
             ]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Fixture.actions)
        XCTAssertEqual(layout.linkDiagnostics, [
            .duplicateIdentityID(2), .ambiguousIdentity(bundleID: "example.editor"),
            .missingIdentity(.init(profile: 0, layer: 3)), .duplicateLayerReference(profile: 0, id: 0),
        ])
        XCTAssertNil(layout.linkedLayer(forBundleID: "example.editor", path: "/Applications/Editor.app", profile: 0))
        XCTAssertNil(layout.linkedLayer(forBundleID: "example.editor", path: nil, profile: 0))
        XCTAssertEqual(layout.linkedLayer(forBundleID: "example.other", path: nil, profile: 0),
                       LayerPosition(profile: 0, layer: 4))
    }

    func testSavedDeviceMacroHasInertBindingMetadata() throws {
        let map = Data("""
            {"macros":[{"id":38,"name":"Device Dictation","body":"never execute"}],
             "profiles":[{"layers":[{"name":"A","layout":\(grid)}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Fixture.actions)
        let layer = try XCTUnwrap(layout[Fixture.first])
        XCTAssertEqual(layer.keys[0].name, "Device Dictation")
        XCTAssertEqual(layer.keys[0].detail, "Device macro")
        XCTAssertEqual(layer.keys[0].kind, .deviceMacro)
        XCTAssertNil(layer.keys[0].route)
        XCTAssertFalse(layer.canObserve(1))
        XCTAssertEqual(layer.rehearsalEligibility(for: 1), .deviceMacro(key: 1))
        XCTAssertTrue(layer.canObserve(2))
        XCTAssertEqual(layer.rehearsalEligibility(for: 2), .eligible)
        XCTAssertTrue(layer.canObserve(3))
        XCTAssertEqual(layer.rehearsalEligibility(for: 3), .vendorIntegration(key: 3))
    }

    private let grid = """
        {"keymap":[["KA_A38","SA_1"],["KV_OAI_AG02","B","C","D"],["A","B","C","D"],["A","B","C"]]}
        """
}
