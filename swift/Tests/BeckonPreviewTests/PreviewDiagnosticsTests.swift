import Combine
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PreviewDiagnosticsTests: XCTestCase {
    func testOptInCapturesOneAnonymousShortcutAndLEDPairThenExpires() async throws {
        var lines: [String] = []
        var now: TimeInterval = 25
        XCTAssertNil(PreviewDiagnostics(arguments: [], output: { lines.append($0) }))
        let trace = try XCTUnwrap(PreviewDiagnostics(arguments: ["--diagnostics"], now: { now },
                                                     output: { lines.append($0) }))
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let position = DailySetupFixture.layer
        var prefs = monitor.preferences
        let groups = try await fixture.choices()
        let voice = try XCTUnwrap(groups.flatMap(\.options).first { $0.trigger == .hold })
        XCTAssertTrue(prefs.bind(voice, to: DailySetupFixture.mic, in: fixture.layout))
        prefs.setKeyLighting(.presses, for: .bluetooth, layout: fixture.layout)
        let saved = await monitor.savePreferences(prefs, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review, includeLayerSettings: true)
        XCTAssertTrue(enabled)
        var subscriptions = Set<AnyCancellable>()
        trace.observe(monitor, subscriptions: &subscriptions, visible: { false })
        monitor.receive(.activity(1, .edge(route: "SA_24", down: true), 100, .ready, true))
        await monitor.bindings.job?.value
        monitor.receive(.keyLighting(1, position, .init(restoring: false, count: 2, status: .sent)))
        monitor.receive(.keyLighting(1, position, .init(restoring: false, count: 2, status: .accepted)))
        monitor.receive(.activity(1, .edge(route: "SA_24", down: false), 1_250, .ready, false))
        monitor.receive(.keyLighting(1, position, .init(restoring: true, count: 2, status: .sent)))
        monitor.receive(.keyLighting(1, position, .init(restoring: true, count: 2, status: .unconfirmed)))
        monitor.receive(.glow(1, position, .rejected))
        fixture.voice.failAtPress = true
        monitor.receive(.activity(1, .edge(route: "SA_24", down: true), 1_500, .ready, true))
        await monitor.bindings.job?.value
        monitor.receive(.activity(1, .edge(route: "SA_24", down: false), 1_600, .ready, false))
        XCTAssertEqual(lines.filter { $0.hasPrefix("preview action=") },
                       ["preview action=shortcutDown", "preview action=shortcutUp", "preview action=failed"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("preview lights=") }, [
            "preview lights=update count=2 result=sent", "preview lights=update count=2 result=accepted",
            "preview lights=restore count=2 result=sent", "preview lights=restore count=2 result=unconfirmed",
            "preview lights=layer result=rejected"
        ])
        XCTAssertTrue(lines.contains { $0.contains("pairs=1") && $0.contains("visible=false") })
        for privateValue in ["Talker", "Rex", "SA_24", "private-error", "⌘", "mic-left", "Applications", "test-pad"] {
            XCTAssertFalse(lines.contains { $0.contains(privateValue) })
        }
        let recorded = lines
        now += 900
        monitor.receive(.activity(1, .edge(route: "SA_23", down: true), 2_000, .ready, true))
        monitor.receive(.keyLighting(1, position, .init(restoring: false, count: 2, status: .sent)))
        monitor.receive(.glow(1, position, .accepted))
        monitor.receive(.activity(1, .edge(route: "SA_23", down: false), 2_100, .ready, false))
        monitor.receive(.activity(1, .edge(route: "SA_17", down: true), 2_200, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_17", down: false), 2_300, .ready, false))
        await monitor.bindings.job?.value
        monitor.stop()
        XCTAssertEqual(lines, recorded)
    }
}
