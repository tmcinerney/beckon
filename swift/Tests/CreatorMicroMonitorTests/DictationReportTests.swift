import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor
@testable import AppActivation

@MainActor
final class DictationReportTests: XCTestCase {
    func testBothWideCapOverlapOrdersDriveOneShortcutAndOneGroupedPaintAndRelease() async throws {
        for order in [[23, 24], [24, 23]] {
            let rig = try await DictationRig.start()
            defer { rig.monitor.stop() }
            let first = order[0]
            let other = order[1]

            rig.edge(first, down: true)
            await rig.finishAdmission()
            let paintID = try rig.assertPaint()
            rig.reply(to: paintID, method: "lights.preview")
            XCTAssertEqual(rig.monitor.keyLightReport?.status, .sent)
            rig.reply(to: paintID)
            XCTAssertEqual(rig.monitor.keyLightReport?.status, .accepted)
            XCTAssertEqual(rig.monitor.keyLightReport, .init(restoring: false, count: 2, status: .accepted))
            let painted = rig.device.driver.writes.count

            rig.edge(other, down: true)
            rig.edge(first, down: false)
            XCTAssertEqual(rig.ink.events, [.down])
            XCTAssertEqual(rig.monitor.feedback.indicators, [DictationRig.mic: .shortcut])
            XCTAssertEqual(rig.device.driver.writes.count, painted)

            rig.edge(other, down: false)
            XCTAssertEqual(rig.ink.events, [.down, .up])
            XCTAssertTrue(rig.monitor.feedback.indicators.isEmpty)
            XCTAssertEqual(rig.monitor.session.completed, 1)
            XCTAssertEqual(rig.device.driver.writes.count, painted, "Release waits for the HID cooldown")
            rig.completeCooldown(after: paintID)
            let clearID = try rig.assertClear(after: painted)
            XCTAssertEqual(rig.monitor.keyLightReport, .init(restoring: true, count: 2, status: .sent))
            rig.reply(to: clearID)
            XCTAssertEqual(rig.monitor.keyLightReport, .init(restoring: true, count: 2, status: .accepted))

            rig.edge(first, down: false)
            rig.edge(other, down: false)
            XCTAssertEqual(rig.ink.events, [.down, .up])
            XCTAssertEqual(try rig.lightCommands().count, 2)
            let report = rig.monitor.outcomes
            XCTAssertEqual(report.counts.holds, 1)
            XCTAssertEqual(report.counts.releases, 1)
            XCTAssertEqual(report.counts.interrupted, 0)
            XCTAssertEqual(report.lastUpdate?.report.status, .accepted)
            XCTAssertEqual(report.lastRestore?.report.status, .accepted)
            XCTAssertEqual(report.lastUpdate?.report.count, 2)
            XCTAssertEqual(report.lastUpdate?.layer, 2)
            rig.monitor.resetCounts()
            XCTAssertEqual(report.counts, .init())
            XCTAssertNil(report.lastUpdate)
            XCTAssertNil(report.lastRestore)
        }
    }

    func testClearAllDuringPendingRepliesDoesNotRepopulateHistory() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        rig.edge(24, down: true)
        await rig.finishAdmission()
        let paintID = try rig.assertPaint()
        let painted = rig.device.driver.writes.count
        rig.edge(24, down: false)
        rig.completeCooldown(after: paintID)
        let clearID = try rig.assertClear(after: painted)
        rig.monitor.resetCounts()
        rig.reply(to: paintID)
        rig.reply(to: clearID)
        XCTAssertNil(rig.monitor.outcomes.lastUpdate)
        XCTAssertNil(rig.monitor.outcomes.lastRestore)
        XCTAssertNil(rig.monitor.keyLightReport)
        XCTAssertEqual(rig.ink.events, [.down, .up])
    }

    func testHistoryRepliesMustMatchTheOriginalConnectionProfileAndOperation() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        let monitor = rig.monitor
        let layer = Fixture.second
        let other = LayerPosition(profile: layer.profile + 1, layer: layer.layer)
        let pending = KeyLightReport(restoring: false, count: 2, status: .sent)
        let reply = KeyLightReport(restoring: false, count: 2, status: .accepted)
        monitor.receive(.keyLighting(1, layer, pending))
        monitor.receive(.keyLightingHistory(7, layer, reply))
        monitor.receive(.keyLightingHistory(1, other, reply))
        monitor.receive(.keyLightingHistory(1, layer, .init(restoring: false, count: 1, status: .accepted)))
        monitor.receive(.keyLightingHistory(1, layer, .init(restoring: true, count: 2, status: .accepted)))
        XCTAssertEqual(monitor.outcomes.lastUpdate?.report, pending)
        XCTAssertNil(monitor.outcomes.lastRestore)
        monitor.receive(.keyLighting(1, layer, .init(restoring: true, count: 2, status: .sent)))
        monitor.receive(.keyLightingHistory(1, layer, reply))
        XCTAssertEqual(monitor.outcomes.lastUpdate?.report, reply)
        XCTAssertEqual(monitor.keyLightReport?.restoring, true)
    }

    func testSecondSideCanTakeOverDuringDeviceAdmission() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        rig.feed.beforeConfirm = { [weak rig] in
            rig?.edge(24, down: true)
            rig?.edge(23, down: false)
        }
        rig.edge(23, down: true)
        await rig.finishAdmission()
        let paintID = try rig.assertPaint()
        rig.reply(to: paintID)
        XCTAssertEqual(rig.monitor.keyLightReport?.status, .accepted)
        let painted = rig.device.driver.writes.count

        rig.edge(24, down: false)
        XCTAssertEqual(rig.ink.events, [.down, .up])
        rig.completeCooldown(after: paintID)
        rig.reply(to: try rig.assertClear(after: painted))
        XCTAssertEqual(rig.monitor.keyLightReport?.status, .accepted)
    }

    func testMissingFragmentRetiresStreamClosesShortcutAndClearsOnlyTheOwnedLights() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        rig.edge(23, down: true)
        await rig.finishAdmission()
        let id = try rig.assertPaint()
        rig.reply(to: id)
        let writes = rig.device.driver.writes.count
        rig.device.receive(#"{"id":12,"result":"#)
        rig.edge(23, down: false) // Looks like nested content. Never reparse it as the release.
        XCTAssertEqual(rig.ink.events, [.down])
        XCTAssertTrue(rig.device.session.checkEnvironment())
        XCTAssertFalse(rig.device.session.checkEnvironment(at: ProcessInfo.processInfo.systemUptime + 3))
        rig.deliver()
        XCTAssertEqual(rig.ink.events, [.down, .up])
        XCTAssertEqual(rig.monitor.session.link, .unavailable)
        XCTAssertFalse(rig.monitor.bindings.enabled)
        _ = try rig.assertClear(after: writes)
        rig.edge(23, down: true)
        await rig.finishAdmission()
        XCTAssertEqual(rig.ink.events, [.down, .up])
    }

    func testBrokenReportOrInvalidEdgeImmediatelyClosesOutputDuringHold() async throws {
        for broken in [true, false] {
            let rig = try await DictationRig.start()
            defer { rig.monitor.stop() }
            rig.edge(24, down: true)
            await rig.finishAdmission()
            if broken {
                rig.device.driver.input?(.report(1, 6, [6, 2, 7, 0], 100))
            } else {
                rig.device.receive(#"{"m":"kb.sa","p":{"sa":24,"act":"invalid"}}"#)
            }
            rig.deliver()
            XCTAssertEqual(rig.ink.events, [.down, .up])
            XCTAssertFalse(rig.monitor.bindings.enabled)
        }
    }

    func testUnrelatedReportsAndShortFragmentsCannotEndAHealthyHold() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        rig.edge(24, down: true)
        await rig.finishAdmission()
        rig.device.receive(#"{"m":"ignored","p":"#)
        rig.device.driver.input?(.report(1, 6, [6, 1, 1, 33], 130))
        rig.device.driver.input?(.report(1, 6, [6, 3, 1, 33], 135))
        rig.device.receive(#"{"x":1}}"#)
        XCTAssertTrue(rig.device.session.checkEnvironment(at: ProcessInfo.processInfo.systemUptime + 10))
        rig.deliver()
        XCTAssertEqual(rig.ink.events, [.down])
        rig.edge(24, down: false)
        XCTAssertEqual(rig.ink.events, [.down, .up])
    }

    func testDisconnectReleasesBothHeldContactsWithoutWritingToALostOrReplacementPad() async throws {
        let rig = try await DictationRig.start()
        defer { rig.monitor.stop() }
        rig.edge(24, down: true)
        await rig.finishAdmission()
        let paintID = try rig.assertPaint()
        rig.reply(to: paintID)
        rig.edge(23, down: true)
        let painted = rig.device.driver.writes.count
        rig.device.driver.input?(.removed(1))
        rig.deliver()
        XCTAssertEqual(rig.ink.events, [.down, .up])
        XCTAssertFalse(rig.monitor.bindings.enabled)
        XCTAssertTrue(rig.monitor.feedback.indicators.isEmpty)
        XCTAssertNil(rig.monitor.keyLightReport?.status)
        rig.completeCooldown(after: paintID)
        XCTAssertEqual(rig.device.driver.writes.count, painted)

        // Raw releases from the old listener's HID handle must do nothing.
        rig.edge(24, down: false)
        rig.edge(23, down: false)
        let replacement = rig.device.root.appendingPathComponent("serial-creator_micro_v2-replacement")
        try FileManager.default.copyItem(at: rig.device.cache, to: replacement)
        rig.device.attach(serial: "replacement")
        try rig.device.reply(layer: 2)
        rig.deliver()
        XCTAssertEqual(rig.monitor.session.active, Fixture.second)
        XCTAssertEqual(rig.monitor.outcomes.counts.holds, 1)
        XCTAssertEqual(rig.monitor.outcomes.counts.releases, 1)
        XCTAssertEqual(rig.monitor.outcomes.counts.interrupted, 1)
        XCTAssertNil(rig.monitor.outcomes.lastUpdate)
        XCTAssertNil(rig.monitor.outcomes.lastRestore)
        XCTAssertFalse(rig.monitor.bindings.enabled)
        rig.edge(24, down: false)
        rig.edge(23, down: false)
        XCTAssertEqual(rig.ink.events, [.down, .up])
        XCTAssertEqual(try rig.lightCommands().count, 1)
    }
}

@MainActor
private final class DictationKeyboard {
    enum Event: Equatable { case down, up }
    private(set) var events: [Event] = []
    private(set) var prepared: [String] = []

    func provider() -> HeldShortcutActions {
        HeldShortcutActions(keyboard: .init(canPost: { true }, secure: { false }, busy: { _ in false },
                                           prepare: { [self] chord in
            prepared.append(chord.label)
            return .init(down: { self.events.append(.down) }, up: { self.events.append(.up) })
        }))
    }
}

/// Runs the production admission and output paths on the fixture device.
/// Tests control message delivery and timer firing without opening HID.
private final class DictationFeed: PadFeed {
    private let device: DeviceFixture
    @MainActor var beforeConfirm: (@MainActor () -> Void)?

    init(device: DeviceFixture) { self.device = device }

    @MainActor
    func permitsAction(_ request: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        guard let check = device.session.prepareAction(request) else { return false }
        let inject = beforeConfirm
        beforeConfirm = nil
        inject?()
        let revision = check.readRevision()
        guard await consent() else { return false }
        return device.session.permitsAction(request, check: check, revision: revision)
    }

    @MainActor
    func fingerprint(connection: UInt64) async -> PadFingerprint? {
        device.session.fingerprint(connection: connection)
    }

    func select(_ request: LayerSelection) { XCTFail("A mic contact changed the layer") }
    func setKeyLighting(_ request: KeyLightingSelection) { device.session.setKeyLighting(request) }
    func clearKeyLighting(connection: UInt64) { device.session.clearKeyLighting(connection: connection) }

    @MainActor
    func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void) {
        device.session.close { done() }
        let completion = device.driver.closeCompletion
        device.driver.closeCompletion = nil
        completion?()
    }
}

@MainActor
private final class DictationRig {
    static let mic = PhysicalKey(position: Fixture.second, number: 11)
    let device: DeviceFixture
    let ink: DictationKeyboard
    let feed: DictationFeed
    let monitor: PadMonitor
    private var time = 0

    private init(device: DeviceFixture, ink: DictationKeyboard, feed: DictationFeed, monitor: PadMonitor) {
        self.device = device
        self.ink = ink
        self.feed = feed
        self.monitor = monitor
    }

    static func start() async throws -> DictationRig {
        let device = try DeviceFixture()
        let ink = DictationKeyboard()
        let provider = ink.provider()
        let target = try HeldShortcutActions.choice(keyCode: 2, modifiers: [.control, .option, .command]).id
        XCTAssertEqual(target.parameters, ["shortcut": "⌃⌥⌘D"])

        let json: [String: Any] = ["profiles": [["name": "Daily workflow", "layers": [
            ["name": "Home", "layout": ["keymap": grid()]],
            ["name": "Rex", "layout": ["keymap": grid(mic: true)]],
        ]]]]
        let keymap = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        let actions = Data(#"{"smartActions":{"SA_23":{"type":"API","name":"Mic","payload":{"id":"beckon-mic"}},"SA_24":{"type":"API","name":"Mic right","payload":{"id":"beckon-mic-right"}}}}"#.utf8)
        let layout = try InputLayout(keymap: keymap, actions: actions)
        try keymap.write(to: device.cache.appendingPathComponent("keymap.json"))
        try actions.write(to: device.cache.appendingPathComponent("smart_actions.json"))
        let store = PadPreferenceStore(url: device.root.appendingPathComponent("preferences/layout.json"))
        var preferences = PadPreferences.initial
        XCTAssertTrue(preferences.bind(target, to: mic, in: layout, trigger: .hold))
        preferences.setKeyLighting(.presses, for: .bluetooth, layout: layout)
        _ = try store.save(preferences, replacing: store.load())

        let feed = DictationFeed(device: device)
        let monitor = PadMonitor(store: store, providers: [provider]) { _ in feed }
        let rig = DictationRig(device: device, ink: ink, feed: feed, monitor: monitor)
        await monitor.loadPreferences()
        monitor.start()
        device.session.start()
        device.attach()
        try device.reply(layer: 2)
        rig.deliver()
        XCTAssertEqual(monitor.session.active, Fixture.second)
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        let review = try await monitor.prepareBindings()
        XCTAssertEqual(review.count, 1)
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
        return rig
    }

    private static func grid(mic: Bool = false) -> [[String]] {
        [Array(repeating: "KC_NONE", count: 2), Array(repeating: "KC_NONE", count: 4),
         Array(repeating: "KC_NONE", count: 4), mic ? ["SA_23", "SA_24", "KC_NONE"] : Array(repeating: "KC_NONE", count: 3)]
    }

    func edge(_ id: Int, down: Bool) {
        time += 40
        device.receive(#"{"m":"kb.sa","p":{"sa":\#(id),"act":\#(down ? 1 : 0)}}"#, time: time)
        deliver()
    }

    func deliver() {
        while !device.messages.isEmpty {
            let batch = device.messages
            device.messages.removeAll()
            for event in batch { monitor.receive(event) }
        }
    }

    func finishAdmission() async {
        await monitor.bindings.job?.value
        deliver()
    }

    func reply(to request: Int, method: String = "kb.sa.rgb") {
        let bytes = Array(#"{"id":\#(request),"method":"\#(method)","result":{"status":"ok"}}"#.utf8)
        for offset in stride(from: 0, to: bytes.count, by: 23) {
            let payload = Array(bytes.dropFirst(offset).prefix(23))
            device.driver.input?(.report(1, 6, [6, 2, UInt8(payload.count)] + payload, time))
        }
        deliver()
    }

    func completeCooldown(after id: Int) {
        XCTAssertTrue(device.jobs.contains {
            if case .keyLightingReady(1, id) = $0 { return true }
            return false
        })
        device.session.resumeKeyLighting(connection: 1, requestID: id)
        deliver()
    }

    func lightCommands() throws -> [[String: Any]] {
        var assembler = MessageReassembler()
        return try device.driver.writes.flatMap { report in
            let frame = try XCTUnwrap(Report.Frame(report: report))
            return try assembler.append(frame.payload).map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            }
        }.filter { $0["method"] as? String == "kb.sa.rgb" }
    }

    func assertPaint(file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        XCTAssertEqual(ink.events, [.down], file: file, line: line)
        XCTAssertEqual(ink.prepared, ["⌃⌥⌘D"], file: file, line: line)
        XCTAssertEqual(monitor.feedback.indicators, [Self.mic: .shortcut], file: file, line: line)
        XCTAssertEqual(monitor.keyLightReport?.status, .sent, file: file, line: line)
        let commands = try lightCommands()
        XCTAssertEqual(commands.count, 1, file: file, line: line)
        let command = try XCTUnwrap(commands.first, file: file, line: line)
        let id = try XCTUnwrap(command["id"] as? Int, file: file, line: line)
        XCTAssertEqual(Array(device.driver.writes.dropFirst()), frames(id: id, #"{"b":0.25,"c":16711680,"e":1,"sa":[23,24]}"#),
                       file: file, line: line)
        return id
    }

    func assertClear(after writes: Int, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let commands = try lightCommands()
        XCTAssertEqual(commands.count, 2, file: file, line: line)
        let id = try XCTUnwrap(commands.last?["id"] as? Int, file: file, line: line)
        XCTAssertEqual(Array(device.driver.writes.dropFirst(writes)), frames(id: id, #"{"e":0,"sa":[23,24]}"#),
                       file: file, line: line)
        return id
    }

    private func frames(id: Int, _ parameters: String) -> [[UInt8]] {
        let json = #"{"id":\#(id),"method":"kb.sa.rgb","params":\#(parameters)}"#
        let payload = Array(("\r\n" + json + "\r\n").utf8)
        return stride(from: 0, to: payload.count, by: 61).map { offset in
            let part = Array(payload.dropFirst(offset).prefix(61))
            return [6, 2, UInt8(part.count)] + part + Array(repeating: 0, count: 61 - part.count)
        }
    }
}
