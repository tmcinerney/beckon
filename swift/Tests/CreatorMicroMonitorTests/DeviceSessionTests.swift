import Foundation
import XCTest
@testable import CreatorMicroMonitor

/// Implements just the HID boundary. DeviceSession, the cache, wire format,
/// timers, ownership and admission run through the same paths as the app.
final class RecordingDevice: DeviceTransport {
    var opens = 0
    var writes = [[UInt8]]()
    var closeCompletion: (() -> Void)?
    var input: ((DeviceInput) -> Void)?
    var openFailure: PadLink?
    var writeSucceeds = true
    var failAtWrite: Int?
    func open(receive: @escaping (DeviceInput) -> Void) -> PadLink? {
        opens += 1
        input = receive
        return openFailure
    }
    func write(_ report: [UInt8], to device: UInt) -> Bool {
        writes.append(report)
        return writeSucceeds && writes.count != failAtWrite
    }
    func close(_ done: @escaping () -> Void) {
        input = nil
        closeCompletion = done
    }
}

final class DeviceFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let driver = RecordingDevice()
    let lifetime = DeviceLifetime()
    var otherController = false
    var jobs = [DeviceJob]()
    var messages = [Message]()
    var lease: URL { root.appendingPathComponent("lease") }
    var cache: URL { root.appendingPathComponent("serial-creator_micro_v2-test") }
    lazy var session = DeviceSession(
        driver: driver, lifetime: lifetime, cacheRoot: root, leaseURL: lease,
        ownerPresent: { [unowned self] in self.otherController },
        intentCurrent: { $0.valid(foreground: .init(bundleID: "test.editor", path: nil, pid: 901)) },
        emit: { [unowned self] in self.messages.append($0) },
        schedule: { [unowned self] in self.jobs.append($0) })

    init() throws {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Fixture.keymap().write(to: cache.appendingPathComponent("keymap.json"))
        try Fixture.actions.write(to: cache.appendingPathComponent("smart_actions.json"))
    }

    func attach(_ id: UInt = 1, serial: String? = "test", product: Int? = 0x8297) {
        driver.input?(.attached(.init(id: id, transport: .bluetooth, serial: serial, product: product)))
    }

    func receive(_ json: String, time: Int = 50, device: UInt = 1) {
        let bytes = Array(json.utf8)
        precondition(bytes.count <= Report.maxPayload)
        driver.input?(.report(device, 6, [6, 2, UInt8(bytes.count)] + bytes, time))
    }

    func reply(layer: Int = 1) throws {
        let sent = try XCTUnwrap(driver.writes.last)
        let frame = try XCTUnwrap(Report.Frame(report: sent))
        let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any])
        XCTAssertEqual(request["method"] as? String, "device.status")
        let id = try XCTUnwrap(request["id"] as? Int)
        let message = "{\"id\":\(id),\"result\":{\"profile_index\":0,\"layer_index\":\(layer)}}"
        let payload = Array(message.utf8)
        for offset in stride(from: 0, to: payload.count, by: Report.maxPayload) {
            let bytes = Array(payload.dropFirst(offset).prefix(Report.maxPayload))
            driver.input?(.report(1, 6, [6, 2, UInt8(bytes.count)] + bytes, 15))
        }
    }

    func ready() throws {
        session.start()
        attach()
        try reply()
        jobs.removeAll()
    }

    func select(_ intent: LayerIntent = .init(), token: UInt64 = 1) {
        session.select(.init(position: Fixture.second, from: Fixture.first, connection: token, intent: intent))
    }

    func check() throws -> SelectionCheck {
        guard case .validate(let check)? = jobs.last else { throw TestProblem.missingCheck }
        jobs.removeLast()
        return check
    }

    enum TestProblem: Error { case missingCheck }
    deinit { try? FileManager.default.removeItem(at: root) }
}

final class DeviceSessionTests: XCTestCase {
    func testCompetingControllerPreventsOpeningRatherThanJustSending() throws {
        let fixture = try DeviceFixture()
        fixture.otherController = true
        fixture.session.start()
        XCTAssertEqual(fixture.driver.opens, 0)
        XCTAssertTrue(fixture.driver.writes.isEmpty)
        guard case .link(.otherController)? = fixture.messages.last else {
            return XCTFail("Missing competing-controller status")
        }
        XCTAssertNotNil(ControllerLease(url: fixture.lease))
    }

    func testStatusAndReportsRequireExactlyOneMatchedPadAndAFreshLayout() throws {
        let f = try DeviceFixture()
        f.session.start()
        f.attach()
        XCTAssertEqual(f.driver.writes.count, 1)
        try f.reply()
        guard case .activity(1, .layer(Fixture.first)?, _, .ready, false, nil)? = f.messages.last else {
            return XCTFail("Missing correlated status")
        }
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        guard case .activity(1, .edge("SA_1", true)?, 50, .ready, true, _)? = f.messages.last else {
            return XCTFail("Missing held key")
        }
        try Fixture.keymap(shared: true).write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        guard case .activity(1, .invalidLayer?, _, .layoutChanged, true, _)? = f.messages.dropLast().last,
              case .activity(1, nil, _, .layoutChanged, false, _)? = f.messages.last else {
            return XCTFail("Mapping changes must cancel attribution, then drain the held switch")
        }
        f.attach(2)
        guard case .link(.multiple)? = f.messages.last else { return XCTFail("Two pads") }
        f.driver.input?(.removed(1))
        XCTAssertEqual(f.driver.writes.count, 2)
        f.driver.input?(.removed(2))
        f.attach(3, serial: nil)
        XCTAssertEqual(f.driver.writes.count, 2, "unmatched pad is browse only")
    }

    func testLiveActionChecksCurrentConnectionPositionRevisionAndContactHistory() throws {
        let f = try DeviceFixture()
        try f.ready()
        let revision = try Fixture.layout().revision
        let request = LiveActionCheck(connection: 1, position: Fixture.first, revision: revision)
        XCTAssertNil(f.session.prepareAction(.init(connection: 2, position: Fixture.first, revision: revision)))
        XCTAssertNil(f.session.prepareAction(.init(connection: 1, position: Fixture.second, revision: revision)))
        XCTAssertNil(f.session.prepareAction(.init(connection: 1, position: Fixture.first, revision: "stale")))
        let check = try XCTUnwrap(f.session.prepareAction(request))
        let fresh = check.readRevision()
        XCTAssertTrue(f.session.permitsAction(request, check: check, revision: fresh))
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        XCTAssertNil(f.session.prepareAction(request))
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        XCTAssertFalse(f.session.permitsAction(request, check: check, revision: fresh))
        XCTAssertEqual(f.driver.writes.count, 1)
    }

    func testFocusAdmissionRepeatsEnvironmentCheckAfterReadingInput() throws {
        for change in ["owner", "revision", "cache", "retired", "reconnect"] {
            let f = try DeviceFixture()
            try f.ready()
            let request = LiveActionCheck(connection: 1, position: Fixture.first, revision: try Fixture.layout().revision)
            let check = try XCTUnwrap(f.session.prepareAction(request))
            var revision = check.readRevision()
            switch change {
            case "owner": f.otherController = true
            case "revision": revision = "unexpected"
            case "cache":
                try Fixture.actions.write(to: f.cache.appendingPathComponent("smart_actions.json"), options: .atomic)
            case "retired": f.lifetime.retire()
            default:
                f.driver.input?(.removed(1))
                f.attach()
                try f.reply()
            }
            XCTAssertFalse(f.session.permitsAction(request, check: check, revision: revision), change)
        }
    }

    func testDelayedValidationCannotBypassPauseContactOrStop() throws {
        let f = try DeviceFixture()
        try f.ready()
        let cancelled = LayerIntent()
        f.select(cancelled)
        let first = try f.check()
        cancelled.cancel()
        f.session.finish(first, revision: first.readRevision())
        XCTAssertEqual(f.driver.writes.count, 1)
        f.select()
        let second = try f.check()
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        f.session.finish(second, revision: second.readRevision())
        XCTAssertEqual(f.driver.writes.count, 1)
        f.select()
        let third = try f.check()
        f.lifetime.retire()
        f.session.finish(third, revision: third.readRevision())
        XCTAssertEqual(f.driver.writes.count, 1)
    }

    func testOnlyOneSetAndOneReadbackWithNoReadbackAfterRetirement() throws {
        for stop in [false, true] {
            let f = try DeviceFixture()
            try f.ready()
            let once = LayerIntent()
            f.select(once)
            let change = try f.check()
            f.session.finish(change, revision: change.readRevision())
            f.session.finish(change, revision: change.readRevision())
            XCTAssertEqual(f.driver.writes.count, 2)
            guard case .deadline(let token, let set)? = f.jobs.last else { return XCTFail("Missing deadline") }
            XCTAssertEqual(set.layer, 2)
            XCTAssertEqual(f.driver.writes.last, set.report())
            if stop { f.lifetime.retire() }
            f.session.expire(set, connection: token)
            f.session.expire(set, connection: token)
            XCTAssertEqual(f.driver.writes.count, stop ? 2 : 3)
            if !stop {
                guard case .deadline(_, let read)? = f.jobs.last else { return XCTFail("No readback") }
                XCTAssertNil(read.layer)
                f.session.expire(read, connection: token)
                XCTAssertEqual(f.driver.writes.count, 3)
                guard case .activity(_, .invalidLayer?, _, .unconfirmed, _, _)? = f.messages.last else {
                    return XCTFail("An unconfirmed change cannot retain a trusted position")
                }
            }
        }
    }

    func testAnAdmittedAppSwitchKeepsItsOriginThroughAReadback() throws {
        let f = try DeviceFixture()
        try f.ready()
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("prefs/layout.json"))
        var p = PadPreferences.initial
        p.setFollowing(true, layout: try Fixture.layout())
        let saved = try store.save(p, replacing: store.load())
        let grant = FollowPermission(app: .init(bundleID: "test.editor", path: nil, pid: 901),
                                     store: store, snapshot: saved, revision: 4)
        f.select(LayerIntent(permission: grant))
        let check = try f.check()
        f.session.finish(check, revision: check.readRevision())
        guard case .deadline(let token, let request)? = f.jobs.last else { return XCTFail("No switch") }
        guard case .activity(_, nil, _, .changing(Fixture.second, .application), _, _)? = f.messages.last else {
            return XCTFail("Missing cause")
        }
        f.session.expire(request, connection: token)
        guard case .activity(_, nil, _, .changing(Fixture.second, .application), _, _)? = f.messages.last else {
            return XCTFail("Status readback lost origin")
        }
        try f.reply(layer: 2)
        guard case .activity(_, .layer(Fixture.second)?, _, .ready, false, .application)? = f.messages.last else {
            return XCTFail("Readback must retain the app origin")
        }
    }

    func testExternalOptOutBetweenValidationAndSendRevokesPendingSwitch() throws {
        let f = try DeviceFixture()
        try f.ready()
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("local/pad-layout.json"))
        var draft = PadPreferences()
        draft.setFollowing(true, layout: try Fixture.layout())
        let consent = try store.save(draft, replacing: store.load())
        let permission = FollowPermission(app: .init(bundleID: "test.editor", path: nil, pid: 901),
                                     store: store, snapshot: consent, revision: 9)
        f.select(LayerIntent(permission: permission))
        let change = try f.check()
        let revision = change.readRevision()
        _ = try store.save(PadPreferences(), replacing: consent)
        f.session.finish(change, revision: revision)
        XCTAssertEqual(f.driver.writes.count, 1)
        guard case .preferencesChanged(9)? = f.messages.last else { return XCTFail("Missing stale opt-in") }
    }

    func testConcurrentOwnerOrChangedLayoutDuringValidationBlocksTheWrite() throws {
        for owner in [false, true] {
            let f = try DeviceFixture()
            try f.ready()
            f.select()
            let request = try f.check()
            let revision = request.readRevision()
            f.otherController = owner
            if !owner {
                try Fixture.actions.write(to: f.cache.appendingPathComponent("smart_actions.json"), options: .atomic)
            }
            f.session.finish(request, revision: revision)
            XCTAssertEqual(f.driver.writes.count, 1)
            if owner {
                guard case .link(.otherController)? = f.messages.last else { return XCTFail("Missing other app") }
                XCTAssertFalse(f.lifetime.active)
            } else {
                guard case .activity(_, _, _, .layoutChanged, _, _)? = f.messages.last else {
                    return XCTFail("Missing stale revision")
                }
            }
        }
    }

    func testLeaseOutlivesManagerCancellationAndItsLastCallback() throws {
        let f = try DeviceFixture()
        try f.ready()
        let callback = try XCTUnwrap(f.driver.input)
        var done = false
        f.session.close { done = true }
        XCTAssertFalse(done)
        XCTAssertNil(ControllerLease(url: f.lease))
        let before = f.messages.count
        callback(.removed(1))
        XCTAssertEqual(f.messages.count, before)
        try XCTUnwrap(f.driver.closeCompletion)()
        f.driver.closeCompletion = nil
        XCTAssertTrue(done)
        XCTAssertNotNil(ControllerLease(url: f.lease))
    }

    func testMalformedSelectorSchedulesOnlyOneRecoveryUntilReconnect() throws {
        let f = try DeviceFixture()
        try f.ready()
        for _ in 0..<5 { f.receive(#"{"m":"kb.pl","p":{"p":0,"l":"invalid"}}"#) }
        XCTAssertEqual(f.driver.writes.count, 2)
        f.select()
        XCTAssertEqual(f.jobs.count, 1)
        guard case .deadline(_, let recovery) = f.jobs.first else { return XCTFail("Missing recovery") }
        XCTAssertNil(recovery.layer)
    }

    func testConflictingReadbackAndLateSelectorRemainPassiveUntilReady() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.select()
        let check = try f.check()
        f.session.finish(check, revision: check.readRevision())
        guard case .deadline(let token, let request)? = f.jobs.last else { return XCTFail("No switch") }
        f.session.expire(request, connection: token)
        try f.reply(layer: 1)
        guard case .activity(_, .layer(Fixture.first)?, _, .different, false, nil)? = f.messages.last else {
            return XCTFail("Conflicting readback cannot trigger actions")
        }
        // A late selector for the requested layer cannot prove a new gesture.
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        guard case .activity(_, .layer(Fixture.second)?, _, .ready, false, nil)? = f.messages.last else {
            return XCTFail("An ambiguous selector should restore readiness only")
        }
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        guard case .activity(_, .layer(Fixture.first)?, _, .ready, false, .sensor)? = f.messages.last else {
            return XCTFail("Following fresh gesture must be a sensor change")
        }
    }

    func testRecoveryStatusHasNoActionSourceThenNextSensorIsFresh() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":"invalid"}}"#)
        try f.reply(layer: 2)
        guard case .activity(_, .layer(Fixture.second)?, _, .ready, false, nil)? = f.messages.last else {
            return XCTFail("Recovery is not a sensor change")
        }
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        guard case .activity(_, .layer(Fixture.first)?, _, .ready, false, .sensor)? = f.messages.last else {
            return XCTFail("Missing fresh sensor")
        }
    }

    func testDeviceRefusesWriteOrOpenWithoutRetrying() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.driver.writeSucceeds = false
        f.select()
        let change = try f.check()
        f.session.finish(change, revision: change.readRevision())
        XCTAssertEqual(f.driver.writes.count, 2)
        XCTAssertTrue(f.jobs.isEmpty)
        guard case .activity(_, .invalidLayer?, _, .unconfirmed, _, _)? = f.messages.last else {
            return XCTFail("Must stop trusting active layer")
        }
        let denied = try DeviceFixture()
        denied.driver.openFailure = .needsAccess
        denied.session.start()
        denied.attach()
        guard case .link(.needsAccess)? = denied.messages.last else { return XCTFail("Lost permission result") }
        XCTAssertTrue(denied.driver.writes.isEmpty)
    }

    func testSecondPadDoesNotEraseFirstPadsContact() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.attach(2)
        f.driver.input?(.removed(2))
        try f.reply()
        f.jobs.removeAll()
        f.select(token: 3)
        XCTAssertTrue(f.jobs.isEmpty)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        f.select(token: 3)
        XCTAssertEqual(f.jobs.count, 1)
    }

    @MainActor
    private func verifyBrowseOnly(serial: String?, product: Int?) throws {
        let f = try DeviceFixture()
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("local.json"))
        let monitor = PadMonitor(store: store) { _ in fatalError("Using synthetic device messages") }
        func drain() {
            for message in f.messages { monitor.receive(message) }
            f.messages.removeAll()
        }

        f.session.start()
        f.attach(serial: serial, product: product)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        drain()
        XCTAssertEqual(monitor.session.control, .browseOnly)
        XCTAssertNil(monitor.session.active)
        XCTAssertNil(monitor.session.layout?[monitor.displayedPosition]?.name)
        monitor.browse(Fixture.second)
        XCTAssertEqual(monitor.displayedPosition, Fixture.second)
        monitor.setBrowsing(false)

        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        drain()
        XCTAssertTrue(monitor.session.keyHeld)
        XCTAssertNil(monitor.session.lastKey)
        XCTAssertEqual(monitor.session.pressSequence, 0)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        drain()
        XCTAssertFalse(monitor.session.keyHeld)
        XCTAssertEqual(monitor.session.rawEdges, 2)
        XCTAssertEqual(monitor.session.completed, 0)
        XCTAssertTrue(monitor.session.counts.isEmpty)
        f.select()
        XCTAssertTrue(f.jobs.isEmpty)
        XCTAssertTrue(f.driver.writes.isEmpty)
    }

    @MainActor
    func testMissingSerialCannotTurnASoleSavedMapIntoALiveLayer() async throws {
        try verifyBrowseOnly(serial: nil, product: 0x8297)
    }

    @MainActor
    func testMissingProductCannotTurnASoleSavedMapIntoALiveLayer() async throws {
        try verifyBrowseOnly(serial: "test", product: nil)
    }

    @MainActor
    func testMatchedIdentityStillCreditsAReportedLayerAndPress() async throws {
        let f = try DeviceFixture()
        f.session.start()
        f.attach()
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("local.json"))
        let monitor = PadMonitor(store: store) { _ in fatalError("Using synthetic device messages") }
        for message in f.messages { monitor.receive(message) }
        XCTAssertEqual(monitor.session.active, Fixture.first)
        XCTAssertEqual(monitor.session.control, .ready)
        XCTAssertEqual(monitor.session.counts[PhysicalKey(position: Fixture.first, number: 1)], 1)
        XCTAssertFalse(monitor.session.keyHeld)
        XCTAssertEqual(f.driver.writes.count, 1)
    }

    func testBrowseOnlyPadRetainsRawHoldAcrossMultipleAttachmentsAndInvalidation() throws {
        let f = try DeviceFixture()
        f.session.start()
        f.attach(serial: nil)
        f.attach(2)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.driver.input?(.removed(2))
        guard case .activity(3, nil, _, .browseOnly, true, _)? = f.messages.last else {
            return XCTFail("The reconnected Browse-only pad still has a raw contact")
        }
        try Fixture.keymap(shared: true).write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        guard case .activity(3, .invalidLayer?, _, .layoutChanged, true, _)? = f.messages.dropLast().last,
              case .activity(3, nil, _, .layoutChanged, false, _)? = f.messages.last else {
            return XCTFail("A stale Browse-only layout must retain and drain the raw contact")
        }
        XCTAssertTrue(f.driver.writes.isEmpty)
    }

    func testInvalidatingSeriallessCacheNeverResumesAttribution() throws {
        let f = try DeviceFixture()
        f.session.start()
        f.attach(serial: nil)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        try Fixture.keymap(shared: true).write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        guard case .activity(_, _, _, .layoutChanged, _, _)? = f.messages.last else {
            return XCTFail("A Browse-only attachment must not attribute against an old cache")
        }
        XCTAssertTrue(f.driver.writes.isEmpty)
    }

    func testNewCacheDirectoryRechecksWhetherTheMatchIsUnique() throws {
        for serial in ["test", nil] {
            let f = try DeviceFixture()
            f.session.start()
            f.attach(serial: serial)
            try FileManager.default.createDirectory(
                at: f.root.appendingPathComponent("serial-creator_micro_v2-second"),
                withIntermediateDirectories: false)
            XCTAssertEqual(f.session.checkEnvironment(), serial != nil)
        }
    }

    func testReleaseDuringMultipleAttachmentsDoesNotLeaveTheFirstPadHeld() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.attach(2)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        f.driver.input?(.removed(2))
        try f.reply()
        f.jobs.removeAll()
        f.select(token: 3)
        _ = try f.check()
    }
}
