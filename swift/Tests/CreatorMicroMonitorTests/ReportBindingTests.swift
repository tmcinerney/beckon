import BeckonActions
import Foundation
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class ReportBindingTests: XCTestCase {
    func testSixIndependentAgentKeysFromReportsToFocus() async throws {
        let codes = [91, 24, 53, 11, 42, 88]
        let signals = codes.map { "SA_\($0)" }
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixture.keymap()) as? [String: Any])
        var profiles = try XCTUnwrap(data["profiles"] as? [[String: Any]])
        var layers = try XCTUnwrap(profiles[0]["layers"] as? [[String: Any]])
        let empty = Array(repeating: "KC_NONE", count: 4)
        layers[1]["layout"] = ["keymap": [Array(signals.prefix(2)), Array(signals.suffix(4)),
                                          empty, Array(empty.prefix(3))]]
        profiles[0]["layers"] = layers
        let keymap = try JSONSerialization.data(withJSONObject: ["profiles": profiles])
        let actions = try JSONSerialization.data(withJSONObject: ["smartActions":
            Dictionary(uniqueKeysWithValues: signals.map {
                ($0, ["type": "API", "name": "Agent", "payload": ["id": "test." + $0]] as [String: Any])
            })])
        try await verifySixSignals(codes, keymap: keymap, actions: actions)
    }

    func verifySixSignals(_ codes: [Int], keymap: Data, actions: Data) async throws {
        let fixture = try DeviceFixture()
        try keymap.write(to: fixture.cache.appending(path: "keymap.json"))
        try actions.write(to: fixture.cache.appending(path: "smart_actions.json"))
        let rex = RecordingRexClient()
        rex.available = (1...6).map { PinnedFixture.makeTarget(String($0)) }
        let store = PadPreferenceStore(url: fixture.root.appending(path: "settings/pad-layout.json"))
        let monitor = PadMonitor(store: store, providers: [RexActions(rex)]) { _ in NoLayerWritesFeed() }
        defer { monitor.stop() }
        func drain() {
            for message in fixture.messages { monitor.receive(message) }
            fixture.messages.removeAll()
        }

        monitor.start()
        try fixture.ready()
        fixture.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#, time: 30)
        drain()
        XCTAssertEqual(monitor.session.active, Fixture.second)
        let layout = try XCTUnwrap(monitor.session.layout)
        var preferences = PadPreferences.initial
        for (i, target) in rex.available.enumerated() {
            let key = PhysicalKey(position: Fixture.second, number: i + 1)
            XCTAssertTrue(preferences.bind(target.reference, to: key, in: layout))
        }
        _ = try store.save(preferences, replacing: store.load())
        await monitor.loadPreferences()
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
        for (i, code) in codes.enumerated() {
            let start = 100 + 1000 * i
            fixture.receive(#"{"m":"kb.sa","p":{"act":1,"sa":\#(code)}}"#, time: start)
            drain()
            XCTAssertEqual(rex.requests.count, i)
            XCTAssertEqual(monitor.session.lastKey?.number, i + 1)
            fixture.receive(#"{"m":"kb.sa","p":{"act":0,"sa":\#(code)}}"#, time: start + 150)
            drain()
            await monitor.bindings.job?.value
            XCTAssertEqual(rex.requests, Array(rex.available.prefix(i + 1)))
        }
        XCTAssertEqual(monitor.session.completed, 6)
        XCTAssertEqual(fixture.driver.writes.count, 1, "Only initial device.status may reach HID")
    }
}
