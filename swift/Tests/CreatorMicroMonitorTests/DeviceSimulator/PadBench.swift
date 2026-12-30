import Foundation
import RexFocus
import XCTest
@testable import CreatorMicroMonitor
@testable import AppActivation

/// A reduced layout with the observed 0.7 route topology. No serial, user
/// configuration, client IDs, or device writes come from the host Mac.
private enum SimulatedLayout {
    static func install(in root: URL, agentBacklightOff: Bool) throws {
        let folder = root.appending(path: "serial-creator_micro_v2_pro-fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let actions: [String: Any] = Dictionary(uniqueKeysWithValues: (Array(17...30) + Array(35...40)).map {
            ("SA_\($0)", ["type": "API", "name": "Control \($0)", "payload": ["id": "sample.\($0)"]] as [String: Any])
        })
        let top = [["SA_24", "-"], ["SA_17", "SA_18"], ["SA_25", "SA_26"], ["SA_35", "SA_36"], ["-", "-"]]
        let row = [["-", "-", "-", "-"], ["SA_19", "SA_20", "SA_21", "SA_22"],
                   ["SA_27", "SA_28", "SA_29", "SA_30"], ["SA_37", "SA_38", "SA_39", "SA_40"],
                   ["-", "-", "-", "-"]]
        let bottom = [["SA_23", "SA_24"], ["SA_23", "SA_24"], ["KA_A1", "KA_A1"],
                      ["KA_A1", "KA_A1"], ["KV_OAI_ACT10", "KV_OAI_ACT11"]]
        let layers: [[String: Any]] = (0..<5).map { i in
            let grid = [top[i], row[i],
                        ["-", "-", "-", "-"], bottom[i] + ["-"]]
            let lights: [String: Any] = [
                "backlight": ["effect": agentBacklightOff && i == 1 ? "off" : "solid",
                              "color": 42, "brightness": 0.12, "speed": 0.5, "magic": 1],
                "underglow": ["effect": "breath", "color": 0xcc0020 + i,
                              "brightness": 0.85, "speed": 0.3, "magic": 0.4],
            ]
            var layer: [String: Any] = ["name": "Layer \(i + 1)", "id": 30 - i,
                                         "layout": ["keymap": grid], "lights": lights]
            if i > 0 { layer["linkedAppId"] = i + 1 }
            return layer
        }
        let links: [[String: Any]] = (2...5).map { ["id": $0, "name": "Sample \($0)", "process": "example.app\($0)"] }
        let data = try JSONSerialization.data(withJSONObject: ["smartActions": actions], options: .sortedKeys)
        let map: [String: Any] = ["linkedApps": links, "profiles": [["name": "Fixture", "layers": layers]]]
        let keymap = try JSONSerialization.data(withJSONObject: map, options: .sortedKeys)
        try data.write(to: folder.appending(path: "smart_actions.json"))
        try keymap.write(to: folder.appending(path: "keymap.json"))
    }
}

@MainActor
struct PadBench {
    let device: VirtualMicro
    let monitor: PadMonitor
    let mac: SimulatedMac
    let root: URL

    /// Only tests with the recorded switch layout may opt into a saved map.
    /// The command wrapper supplies an absolute directory, never a serial.
    static var reference: URL? {
        get throws {
            guard let path = ProcessInfo.processInfo.environment["BECKON_TEST_INPUT_CACHE"] else { return nil }
            guard path.hasPrefix("/") else { throw InputLayout.Problem.invalid }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    enum Approval { case disabled, session, remember }

    struct Options {
        var lighting: KeyLightingMode = .presses
        var linking = false
        var glow: GlowMode = .device
        var splitMic = false
        var micLight: BindingLight?
        var agentBacklightOff = false
        var bluetoothLighting: KeyLightingMode?

        @MainActor
        func preferences(_ mac: SimulatedMac, _ transport: Transport,
                         _ map: InputLayout) async throws -> PadPreferences {
            let mic = try mac.shortcut()
            var settings = splitMic ? PadPreferences() : PadPreferences.initial
            for (index, pane) in mac.rex.available.enumerated() {
                let key = PhysicalKey(position: Fixture.second, number: 1 + index)
                XCTAssertTrue(settings.bind(pane.reference, to: key, in: map))
            }
            let key = PhysicalKey(position: Fixture.second, number: 11)
            XCTAssertTrue(settings.bind(mic, to: key, in: map))
            if let micLight {
                let binding = try XCTUnwrap(settings.binding(for: key))
                XCTAssertTrue(settings.setLight(micLight, for: .press, on: binding, in: map))
            }
            settings.setFollowing(linking, layout: map)
            settings.setFocusing(linking, layout: map)
            settings.setKeyLighting(lighting, for: transport, layout: map)
            if let bluetoothLighting { settings.setKeyLighting(bluetoothLighting, for: .bluetooth, layout: map) }
            settings.setGlow(glow, for: transport, layout: map)
            return settings
        }
    }

    static func run(_ transport: Transport, layer: Int = 2, approval: Approval = .session,
                    options: Options = Options(), layoutRoot: URL? = nil, mac: SimulatedMac = SimulatedMac(),
                    test: @MainActor (PadBench) async throws -> Void) async throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appending(path: id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        if layoutRoot == nil { try SimulatedLayout.install(in: root, agentBacklightOff: options.agentBacklightOff) }
        let cache = layoutRoot ?? root
        let directory = try InputCache.directory(in: cache, serial: nil, product: 0x8298)
        let serial = String(directory.lastPathComponent.dropFirst("serial-creator_micro_v2_pro-".count))
        let map = try InputCache.load(in: directory)
        let store = PadPreferenceStore(url: root.appending(path: "preferences/pad-layout.json"))
        let keyboard = mac.globalKeyboard()
        let settings = try await options.preferences(mac, transport, map)
        _ = try store.save(settings, replacing: store.load())
        let pad = VirtualMicro(transport: transport, layer: layer, serial: serial)
        let config = PadSource.Configuration(
            driver: { pad.makeDriver($0) }, cacheRoot: cache, leaseURL: root.appending(path: "lease"),
            ownerPresent: { false }, intentCurrent: { [front = mac.foreground] in
                $0.valid(foreground: front.withLock { $0 })
            })
        let monitor = PadMonitor(store: store, useTimers: true, ownBundleID: "example.preview",
                                 providers: [RexActions(mac.virtualRex), keyboard],
                                 appWorkspace: mac.workspace,
                                 approvals: LocalApprovalStore(defaults: defaults)) {
            PadSource(configuration: config, emit: $0)
        }
        let bench = Self(device: pad, monitor: monitor, mac: mac, root: root)
        monitor.startListening()
        do {
            try await bench.started(on: transport, layer: layer, approval: approval)
            try await test(bench)
        } catch {
            await monitor.shutdown()
            throw error
        }
        await monitor.shutdown()
        XCTAssertEqual(pad.state.faults, [])
        if pad.state.refusedWrites == 0 { XCTAssertFalse(pad.board.incomplete) }
    }

    private func started(on transport: Transport, layer: Int, approval: Approval) async throws {
        try await wait("initial status and preferences") {
            monitor.session.control == .ready && monitor.settingsLoaded && !monitor.settingsBusy
        }
        XCTAssertEqual(monitor.session.active, LayerPosition(profile: 0, layer: layer))
        XCTAssertEqual(monitor.session.power?.percent, 87)
        XCTAssertEqual(monitor.session.transport, transport)
        XCTAssertEqual(device.board.commands, [.status])
        if approval != .disabled {
            let review = try await monitor.prepareBindings()
            XCTAssertEqual(review.count, 3)
            let approved = await monitor.enableBindings(review, includeLayerSettings: true, remember: approval == .remember)
            XCTAssertTrue(approved)
        }
    }

    /// Poll only a named outcome with a bounded timeout. Production timers
    /// run normally. No simulated reply can be inserted by the expectation.
    func wait(_ label: String, timeout: Duration = .seconds(5),
              file: StaticString = #filePath, line: UInt = #line,
              until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !ready() {
            guard ContinuousClock.now < deadline, device.state.faults.isEmpty else {
                let state = monitor.session
                let message = "\(label) · \(state.link) \(state.control) · \(device.board.commands) · \(device.state.faults)"
                XCTFail(message, file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private struct Timeout: Error {}
}
