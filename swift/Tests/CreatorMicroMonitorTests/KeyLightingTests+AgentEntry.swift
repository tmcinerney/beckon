import XCTest
@testable import CreatorMicroMonitor

extension KeyLightingTests {
    @MainActor
    func testEntryLedgerPairsEveryReplyAndForgetsClearedOrSupersededRequests() {
        let history = SessionOutcomes()
        func record(_ batch: Int, _ key: Int, _ request: Int, _ status: GlowStatus) {
            let entry = AgentLightReceipt(batch: batch, key: key, request: request)
            history.record(entry, status: status, at: Fixture.second)
        }
        record(1, 1, 1, .sent)
        record(1, 2, 2, .sent)
        record(1, 2, 2, .accepted)
        record(1, 1, 1, .unconfirmed)
        XCTAssertEqual(history.agentLights?.statuses, [1: .unconfirmed, 2: .accepted])
        record(1, 1, 3, .sent)
        record(1, 1, 1, .accepted)
        XCTAssertEqual(history.agentLights?.statuses, [1: .sent, 2: .accepted])
        record(4, 1, 4, .sent)
        record(1, 1, 3, .accepted)
        XCTAssertEqual(history.agentLights?.statuses, [1: .sent])
        history.clear()
        record(4, 1, 4, .accepted)
        XCTAssertNil(history.agentLights)
    }

    func testAgentReplyAndTimeoutCannotAdmitNewerOrRetiredColours() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        func paint(_ color: UInt32) {
            var update = setup.request(.solid(color: color, brightness: 0.2))
            update.purpose = .agentEntry
            f.session.setKeyLighting(update)
        }
        paint(1)
        let first = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        paint(2)
        try resume(f)
        XCTAssertEqual(try messages(f).count, 1)
        f.receive(#"{"id":\#(first),"method":"kb.sa.rgb","result":{}}"#)
        f.session.resumeAgentLighting(connection: 1, wait: .reply(first))
        f.session.resumeAgentLighting(connection: 2, wait: .spacing(first))
        XCTAssertEqual(try messages(f).count, 1, "A matching reply starts a new gap")
        f.session.resumeAgentLighting(connection: 1, wait: .spacing(first))
        let second = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        XCTAssertNotEqual(first, second)
        paint(3)
        try resume(f)
        f.session.resumeAgentLighting(connection: 1, wait: .spacing(first))
        XCTAssertEqual(try messages(f).count, 2)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        try resume(f)
        f.session.resumeAgentLighting(connection: 1, wait: .reply(second))
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 1, 0])
    }

    func testContactAndReleasePassAWaitingBluetoothStatus() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        var status = setup.request(red)
        status.purpose = .agentEntry
        f.session.setKeyLighting(status)
        let first = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        try resume(f)
        var next = setup.request(.solid(color: 17, brightness: 0.2))
        next.purpose = .agentEntry
        f.session.setKeyLighting(next)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red, keys: [1]))
        try resume(f)
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
        f.session.setKeyLighting(setup.request(.clear, keys: [1]))
        try resume(f)
        XCTAssertEqual(try messages(f).map { params($0)["sa"] as? [Int] }, [[23, 24], [1], [1]])
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 1, 0])
        f.session.resumeAgentLighting(connection: 1, wait: .reply(first))
        XCTAssertEqual(try messages(f).last.flatMap { params($0)["c"] as? Int }, 17)
    }

    func testEmptyKeyLightReceiptRequiresItsMethodAndOutstandingRequest() {
        let request = LayerRequest(lightingID: 38, method: .keys)
        let reply = Data(#"{"result":{},"id":38,"method":"kb.sa.rgb"}"#.utf8)
        XCTAssertEqual(WireDecoder.decode(reply, pending: request), .reply(.acknowledged(38)))
        XCTAssertNil(WireDecoder.decode(reply, pending: nil))
        XCTAssertNil(WireDecoder.decode(reply, pending: LayerRequest(lightingID: 37, method: .keys)))
        XCTAssertNil(WireDecoder.decode(reply, pending: LayerRequest(lightingID: 38)))
        XCTAssertNil(WireDecoder.decode(reply, pending: LayerRequest(id: 38, layer: 2)))
        for invalid in [
            #"{"id":38,"result":{}}"#,
            #"{"id":38,"method":"kb.sa.rgb","result":{"unknown":1}}"#,
            #"{"id":38,"method":"kb.sa.rgb","result":{"error":true}}"#,
            #"{"id":38,"method":"kb.sa.rgb","result":[]}"#,
            #"{"id":38,"method":"kb.sa.rgb","result":null}"#,
            #"{"id":38,"method":"kb.sa.rgb","error":{"code":1},"result":{}}"#,
        ] {
            XCTAssertNil(WireDecoder.decode(Data(invalid.utf8), pending: request), invalid)
        }
        for other in [LayerRequest(lightingID: 38), LayerRequest(id: 38, layer: 2), LayerRequest(id: 38, layer: nil)] {
            let empty = Data(#"{"id":38,"method":"\#(other.method)","result":{}}"#.utf8)
            XCTAssertNil(WireDecoder.decode(empty, pending: other))
        }
    }

    func testObservedReplyStopsRetryAndReleasesConfirmedCleanup() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        var request = setup.request(red)
        request.statusRetry = LayerIntent()
        f.session.setKeyLighting(request)
        let first = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        f.receive(#"{"result":{},"id":\#(first),"method":"kb.sa.rgb"}"#)
        try resume(f)
        f.session.expireKeyLighting(connection: 1, requestID: first)
        XCTAssertEqual(try messages(f).count, 1)
        f.session.clearKeyLighting(connection: 1)
        let reset = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        f.receive(#"{"result":{},"id":\#(reset),"method":"kb.sa.rgb"}"#)
        f.session.close {}
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 0])
    }

    func testLateRefusalForAnotherCurrentKeyBlocksPendingStatusRetry() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red, keys: [1]))
        let prior = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        try resume(f)
        var status = setup.request(red)
        status.statusRetry = LayerIntent()
        f.session.setKeyLighting(status)
        let second = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        XCTAssertNotEqual(prior, second)
        try resume(f)
        f.receive(#"{"id":\#(prior),"error":{"code":400}}"#)
        f.session.expireKeyLighting(connection: 1, requestID: second)
        XCTAssertEqual(try messages(f).count, 2, "Do not retry status on a connection that refused feedback")
    }

    func testInitialAgentPaintHasOneNewAdmissionAndNoRetryLoop() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        var request = setup.request(red)
        let retry = LayerIntent()
        request.statusRetry = retry
        f.session.setKeyLighting(request)
        let first = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        XCTAssertFalse(request.intent.current)
        XCTAssertTrue(retry.current)
        try resume(f)
        f.session.expireKeyLighting(connection: 1, requestID: first)
        let second = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(retry.current)
        try resume(f)
        f.receive(#"{"id":\#(first),"result":{"ok":1}}"#)
        f.session.expireKeyLighting(connection: 1, requestID: second)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .unconfirmed
        else { return XCTFail("A late acknowledgement must not confirm a different paint") }
        XCTAssertEqual(try messages(f).count, 2)
        f.session.clearKeyLighting(connection: 1)
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 1, 0])
    }

    func testInitialAgentRetryDoesNotSurviveSupersessionOrLossOfAccess() throws {
        enum Change: CaseIterable {
            case accepted, refused, cancelled, contact, newColor, pause, switchBack, settings, owner, stopped
        }
        for change in Change.allCases {
            let setup = try Setup(mode: .agents, bindMic: true)
            let f = setup.device
            var request = setup.request(red)
            request.statusRetry = LayerIntent()
            f.session.setKeyLighting(request)
            let first = try XCTUnwrap(try messages(f).last?["id"] as? Int)
            try resume(f)
            switch change {
            case .accepted: f.receive(#"{"id":\#(first),"result":{"status":"ok"}}"#)
            case .refused: f.receive(#"{"id":\#(first),"error":{"code":400}}"#)
            case .cancelled: request.statusRetry?.cancel()
            case .contact: f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
            case .newColor: f.session.setKeyLighting(setup.request(.solid(color: 0x1234, brightness: 0.2)))
            case .pause: f.session.clearKeyLighting(connection: 1)
            case .switchBack:
                f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
                f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
            case .settings: _ = try setup.store.save(.initial, replacing: setup.snapshot)
            case .owner: f.otherController = true
            case .stopped: f.lifetime.retire()
            }
            try resume(f)
            let before = f.driver.writes.count
            f.session.expireKeyLighting(connection: 1, requestID: first)
            XCTAssertEqual(f.driver.writes.count, before, "Unexpected repaint after \(change)")
        }
    }
}
