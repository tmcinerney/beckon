import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class LocalApprovalTests: XCTestCase {
    func testFingerprintRequiresBothFieldsAndPreservesExactSerialBytes() throws {
        let original = try XCTUnwrap(PadFingerprint(product: 0x8297, serial: "test-Ä"))
        XCTAssertEqual(original, PadFingerprint(product: 0x8297, serial: "test-Ä"))
        XCTAssertNotEqual(original, PadFingerprint(product: 0x8298, serial: "test-Ä"))
        XCTAssertNotEqual(original, PadFingerprint(product: 0x8297, serial: "TEST-Ä"))
        XCTAssertNotEqual(original, PadFingerprint(product: 0x8297, serial: "test-A\u{0308}"))
        for badSerial in [nil, "", " ", "test\n", " test", "te\u{0000}st", String(repeating: "x", count: 257)] {
            XCTAssertNil(PadFingerprint(product: 0x8297, serial: badSerial))
        }
        for badProduct in [nil, -1, 0, 65_536] {
            XCTAssertNil(PadFingerprint(product: badProduct, serial: "test"))
        }
    }

    func testReceiptChangesWithPadProfileLayoutAndEverySavedSetting() throws {
        let layout = try twoProfiles()
        let pad = try XCTUnwrap(PadFingerprint(product: 0x8297, serial: "test"))
        let settings = PadPreferences.initial
        let baseline = try receipt(pad, layout, settings)
        XCTAssertEqual(baseline, try receipt(pad, layout, settings))
        XCTAssertNotEqual(baseline, try receipt(XCTUnwrap(PadFingerprint(product: 0x8298, serial: "test")), layout, settings))
        XCTAssertNotEqual(baseline, try receipt(pad, layout, settings, profile: 1))
        XCTAssertNotEqual(baseline, try receipt(pad, Fixture.layout(), settings))
        XCTAssertNil(LocalApproval(pad: pad, profile: 2, layout: layout, preferences: settings))

        let edits: [(String, (inout PadPreferences) -> Void)] = [
            ("wide caps", { $0.wideCaps.removeAll() }),
            ("app follows layer", { $0.setFocusing(true, layout: layout) }),
            ("layer follows app", { $0.setFollowing(true, layout: layout) }),
            ("focus delay", { $0.layerFocusDelay = .relaxed }),
            ("USB preview", { $0.setGlow(.saved, for: .usb, layout: layout) }),
            ("Bluetooth preview", { $0.setGlow(.dim, for: .bluetooth, layout: layout) }),
            ("USB key lighting", { $0.setKeyLighting(.agents, for: .usb, layout: layout) }),
            ("Bluetooth key lighting", { $0.setKeyLighting(.presses, for: .bluetooth, layout: layout) }),
            ("saved layout revision", { $0.layoutRevision = layout.revision }),
            ("binding", { XCTAssertTrue($0.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout)) }),
        ]
        for (label, edit) in edits {
            var modified = settings
            edit(&modified)
            XCTAssertNotEqual(baseline, try receipt(pad, layout, modified), label)
        }
        var malformed = settings
        malformed.wideCaps += settings.wideCaps
        XCTAssertNil(LocalApproval(pad: pad, profile: 0, layout: layout, preferences: malformed))
    }

    func testReceiptSortsParameterKeysButKeepsOpaqueTargetBytes() throws {
        let layout = try Fixture.layout()
        let pad = try XCTUnwrap(PadFingerprint(product: 0x8297, serial: "test"))
        let action = try XCTUnwrap(ActionID(rawValue: "example.open"))
        func bound(_ pairs: [(String, String)]) throws -> LocalApproval {
            var settings = PadPreferences.initial
            var parameters: [String: String] = [:]
            for (name, value) in pairs { parameters[name] = value }
            XCTAssertTrue(settings.bind(.init(action: action, parameters: parameters), to: PinnedFixture.first, in: layout))
            return try receipt(pad, layout, settings)
        }
        let parameters = [("kind", "notes"), ("documentID", "é")]
        let original = try bound(parameters)
        XCTAssertEqual(original, try bound(Array(parameters.reversed())))
        XCTAssertNotEqual(original, try bound([("kind", "notes"), ("documentID", "e\u{0301}")]))
        XCTAssertNotEqual(original, try bound([("kind", "notes"), ("documentID", "É")]))

        var rex = PadPreferences.initial
        XCTAssertTrue(rex.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
        let originalRex = try receipt(pad, layout, rex)
        XCTAssertTrue(rex.bind(PinnedFixture.two.reference, to: PinnedFixture.first, in: layout))
        XCTAssertNotEqual(originalRex, try receipt(pad, layout, rex))
    }

    @MainActor
    func testStorePersistsOnlyTheDigestAndClearsOrRejectsInvalidData() throws {
        let name = "Beckon.LocalApprovalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = LocalApprovalStore(defaults: defaults)
        XCTAssertNil(store.current)
        let pad = try XCTUnwrap(PadFingerprint(product: 0x8297, serial: "test"))
        let value = try receipt(pad, Fixture.layout(), .initial)
        store.current = value
        let data = try XCTUnwrap(defaults.data(forKey: LocalApprovalStore.key))
        XCTAssertEqual(data.count, 32)
        XCTAssertEqual(Set(defaults.persistentDomain(forName: name)?.keys.map { $0 } ?? []), [LocalApprovalStore.key])
        let reopened = LocalApprovalStore(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertEqual(reopened.current, value)
        var altered = data
        altered[0] ^= 1
        defaults.set(altered, forKey: LocalApprovalStore.key)
        XCTAssertNotEqual(reopened.current, value)
        defaults.set(Data([0]), forKey: LocalApprovalStore.key)
        XCTAssertNil(reopened.current)
        defaults.set("bad type", forKey: LocalApprovalStore.key)
        XCTAssertNil(reopened.current)
        reopened.current = nil
        XCTAssertNil(defaults.object(forKey: LocalApprovalStore.key))
    }

    func testLiveFingerprintNeedsCurrentReadyLeaseAndMatchesAcrossTransports() throws {
        let f = try DeviceFixture()
        XCTAssertNil(f.session.fingerprint(connection: 0))
        f.session.start()
        f.attach()
        XCTAssertNil(f.session.fingerprint(connection: 1))
        try f.reply()
        let bluetooth = try XCTUnwrap(f.session.fingerprint(connection: 1))
        XCTAssertNil(f.session.fingerprint(connection: 2))
        f.driver.input?(.removed(1))
        XCTAssertNil(f.session.fingerprint(connection: 1))
        f.driver.input?(.attached(.init(id: 1, transport: .usb, serial: "test", product: 0x8297)))
        try f.reply()
        XCTAssertEqual(bluetooth, f.session.fingerprint(connection: 3))
        XCTAssertNil(f.session.fingerprint(connection: 1))
        f.lifetime.retire()
        XCTAssertNil(f.session.fingerprint(connection: 3))
    }

    func testLiveFingerprintFailsClosedOnMissingIdentityOwnerAndChangedCache() throws {
        for (serial, product) in [(nil, 0x8297), ("", 0x8297), ("test", nil)] as [(String?, Int?)] {
            let f = try DeviceFixture()
            f.session.start()
            f.attach(serial: serial, product: product)
            f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
            XCTAssertNil(f.session.fingerprint(connection: 1))
        }
        let owner = try DeviceFixture()
        try owner.ready()
        owner.otherController = true
        XCTAssertNil(owner.session.fingerprint(connection: 1))
        let stale = try DeviceFixture()
        try stale.ready()
        try Fixture.keymap(shared: true).write(to: stale.cache.appendingPathComponent("keymap.json"), options: .atomic)
        XCTAssertNil(stale.session.fingerprint(connection: 1))
        let multiple = try DeviceFixture()
        try multiple.ready()
        multiple.attach(2)
        XCTAssertNil(multiple.session.fingerprint(connection: 2))
    }

    private func receipt(_ pad: PadFingerprint, _ layout: InputLayout, _ settings: PadPreferences,
                         profile: Int = 0) throws -> LocalApproval {
        try XCTUnwrap(LocalApproval(pad: pad, profile: profile, layout: layout, preferences: settings))
    }

    private func twoProfiles() throws -> InputLayout {
        var document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Fixture.keymap()) as? [String: Any])
        let profiles = try XCTUnwrap(document["profiles"] as? [[String: Any]])
        document["profiles"] = profiles + profiles
        return try InputLayout(keymap: JSONSerialization.data(withJSONObject: document), actions: Fixture.actions)
    }
}
