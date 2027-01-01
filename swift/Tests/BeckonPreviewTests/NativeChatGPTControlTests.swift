import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class NativeChatGPTControlTests: XCTestCase, OffscreenControls {
    func testHandoffRequiresExactVendorCodes() throws {
        let layer = try savedLayer()
        let agent = layer.keys[0]
        let unknown = layer.keys[1]
        let leftMic = layer.keys[10]
        let rightMic = layer.keys[11]
        XCTAssertTrue(VendorLegend.offersChatGPTHandoff(for: [agent]))
        XCTAssertTrue(VendorLegend.offersChatGPTHandoff(for: [leftMic]))
        XCTAssertTrue(VendorLegend.offersChatGPTHandoff(for: [rightMic]))
        XCTAssertTrue(VendorLegend.offersChatGPTHandoff(for: [leftMic, rightMic]))
        XCTAssertTrue(VendorLegend.offersChatGPTHandoff(for: [rightMic, leftMic]))
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: [leftMic, leftMic]))
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: [agent, unknown]))
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: [unknown]))
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: [layer.keys[2]]))
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: []))

        let shadowed = try savedLayer(actions: #"{"smartActions":{"KV_OAI_AG00":{"type":"API","name":"Other","payload":{"id":"replacement"}}}}"#)
        XCTAssertFalse(VendorLegend.offersChatGPTHandoff(for: [shadowed.keys[0]]))
    }

    func testAgentAndWideMicShowHandoffWhileAnUnknownVendorKeyKeepsGenericTreatment() async throws {
        let layer = try savedLayer()
        let pair = try XCTUnwrap(KeyPair(11, 12))
        for (key, group, native) in [(1, nil as KeyPair?, true), (11, pair, true), (2, nil, false)] {
            let face = ControlPresentation(.key(key), layer: layer, pair: group)
            let inspection = ControlInspection(session: MonitorSession(), position: .init(profile: 0, layer: 1),
                                               presentation: face, displayedLayer: layer, readOnly: true)
            let panel = ControlInspector(inspection: inspection, selectedSector: .constant(0), testing: false,
                                         showsPhysicalFeedback: false, canTest: false,
                                         startTest: { _ in XCTFail("Opening the inspector attempted a gesture") }) { EmptyView() }
            let window = OffscreenWindow(panel.environment(\.accessibilityEnabled, true), size: .init(width: 320, height: 330))
            defer { window.close() }
            try await window.settle()
            let labels = text(in: window.host)
            XCTAssertEqual(labels.contains("Managed by ChatGPT Micro"), native)
            XCTAssertEqual(labels.contains { $0.contains("Stop listening") && $0.contains("Settings → Codex Micro") }, native)
            XCTAssertEqual(labels.contains { $0.contains("quit ChatGPT Desktop") && $0.contains("Try again") }, native)
            XCTAssertFalse(labels.contains("Test gestures"))
            if !native { XCTAssertTrue(labels.contains("Managed by the device integration")) }
            XCTAssertFalse(labels.contains("Managed by Input"))
        }
    }

    private func savedLayer(actions: String = #"{"smartActions":{}}"#) throws -> PadLayer {
        let map = Data("""
            {"profiles":[{"layers":[{"name":"Renamed","layout":{"keymap":[
            ["KV_OAI_AG00","KV_OAI_AG06"],["KV_OAI_ACT12","KC_A","KC_NONE","KC_G"],
            ["KC_C","KC_X","KC_Y","KC_Z"],["KV_OAI_ACT10","KV_OAI_ACT11","KC_ENTER"]]}}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Data(actions.utf8))
        return try XCTUnwrap(layout.profiles.first?.first)
    }
}
