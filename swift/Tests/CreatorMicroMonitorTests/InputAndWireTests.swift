import XCTest
@testable import CreatorMicroMonitor

final class InputAndWireTests: XCTestCase {
    func testProfilesUsePositionsAndSkipExecutableActions() throws {
        let layout = try Fixture.layout()
        XCTAssertEqual(layout[Fixture.first]?.name, "First")
        XCTAssertEqual(layout[Fixture.first]?.keys.count, 13)
        XCTAssertNil(layout[Fixture.first]?.keys[2].route)
        XCTAssertEqual(layout[Fixture.first]?.keys[0].detail, "local.test")
        XCTAssertEqual(layout[Fixture.second]?.key(for: "KV_OAI_AG02"), 3)
        XCTAssertNil(layout[LayerPosition(profile: 1, layer: 1)])
        XCTAssertNil(layout[LayerPosition(profile: 0, layer: 0)])
        XCTAssertNil(layout[LayerPosition(profile: 0, layer: 3)])
        XCTAssertThrowsError(try InputLayout(keymap: Fixture.keymap(wrongShape: true), actions: Fixture.actions))
    }

    func testSelectSerialAndRejectAmbiguityAndSymlinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let first = root.appendingPathComponent("serial-creator_micro_v2_pro-ab12", isDirectory: true)
        let second = root.appendingPathComponent("serial-creator_micro_v2_pro-cd34", isDirectory: true)
        for url in [first, second] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: nil, product: 0x8298))
        let matched = try InputCache.directory(in: root, serial: "AB12", product: 0x8298)
        XCTAssertEqual(matched.resolvingSymlinksInPath(), first.resolvingSymlinksInPath())
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "unknown", product: 0x8298))
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "AB12", product: 0x8297))
        let target = second.appendingPathComponent("keymap.json")
        try Fixture.keymap().write(to: target)
        try Fixture.actions.write(to: second.appendingPathComponent("smart_actions.json"))
        XCTAssertEqual(try InputCache.load(in: second).profiles.count, 1)
        try Fixture.actions.write(to: first.appendingPathComponent("smart_actions.json"))
        try fm.createSymbolicLink(at: first.appendingPathComponent("keymap.json"), withDestinationURL: target)
        XCTAssertThrowsError(try InputCache.load(in: first))
    }

    func testSerialMustMatchTheWholeIdentityAfterTheModelPrefix() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let longer = root.appendingPathComponent("serial-creator_micro_v2-other-ab12")
        let exact = root.appendingPathComponent("serial-creator_micro_v2-ab12")
        let pro = root.appendingPathComponent("serial-creator_micro_v2_pro-ab12")
        for url in [longer, pro] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }

        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "ab12", product: 0x8297))
        XCTAssertEqual(try InputCache.directory(in: root, serial: "OTHER-ab12", product: 0x8297)
            .lastPathComponent, longer.lastPathComponent)
        XCTAssertEqual(try InputCache.directory(in: root, serial: "AB12", product: 0x8298)
            .lastPathComponent, pro.lastPathComponent)
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "OTHER-ab12", product: 0x9999))

        try fm.createDirectory(at: exact, withIntermediateDirectories: false)
        XCTAssertEqual(try InputCache.directory(in: root, serial: "ab12", product: 0x8297)
            .lastPathComponent, exact.lastPathComponent)
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "ab12", product: nil))
    }

    func testMissingSerialCanBrowseOnlyOneSaveWithANonemptyIdentity() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let empty = root.appendingPathComponent("serial-creator_micro_v2-")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: nil, product: 0x8297))
        let blank = root.appendingPathComponent("serial-creator_micro_v2-   ")
        try fm.createDirectory(at: blank, withIntermediateDirectories: false)
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "   ", product: 0x8297))
        let valid = root.appendingPathComponent("serial-creator_micro_v2-ab12")
        try fm.createDirectory(at: valid, withIntermediateDirectories: false)
        for serial in [nil, ""] {
            XCTAssertEqual(try InputCache.directory(in: root, serial: serial, product: 0x8297)
                .lastPathComponent, valid.lastPathComponent)
        }
        let another = root.appendingPathComponent("serial-creator_micro_v2-cd34")
        try fm.createDirectory(at: another, withIntermediateDirectories: false)
        XCTAssertThrowsError(try InputCache.directory(in: root, serial: "", product: 0x8297))
    }

    private func frame(_ message: String) -> [UInt8] {
        let data = Array(message.utf8)
        return [6, 2, UInt8(data.count)] + data
    }

    func testFragmentedAndAdjacentNotifications() {
        var wire = WireDecoder()
        XCTAssertEqual(wire.receive(frame(#"{"m":"kb.pl","p":"#), reportID: 6), [])
        let part = #"{"p":0,"l":1}}{"m":"kb.sa","p":{"act":1,"sa":1}}"#
        XCTAssertEqual(wire.receive(frame(part), reportID: 6), [.layer(Fixture.first), Fixture.down])
        let up = frame(#"{"m":"kb.sa","p":{"act":0,"sa":1}}"#)
        XCTAssertEqual(wire.receive(Array(up.dropFirst()), reportID: 6), [Fixture.up])
    }

    func testOtherChannelsMalformedFramesAndForeignRepliesStayInert() {
        var wire = WireDecoder()
        let msg = frame(#"{"m":"kb.sa","p":{"act":1,"sa":1}}"#)
        for b in [[6, 2, 99], [6, 2, 10, 1], [6, 1] + Array(msg.dropFirst(2)),
                  frame(#"{"id":7,"result":{"layer_index":2,"profile_index":0}}"#),
                  frame(#"{"m":"kb.sa","p":{"sa":1,"act":true}}"#),
                  frame(#"{"m":"kb.sa","p":{"sa":1,"act":2}}"#),
                  frame(#"{"m":"kb.sa.exec","p":{"cmd":"ignore"}}"#)] {
            XCTAssertEqual(wire.receive(b, reportID: 6), [])
        }
        XCTAssertEqual(wire.receive(msg, reportID: 7), [])
        XCTAssertEqual(wire.receive(msg, reportID: 6), [Fixture.down])
    }

    func testTransportsAndVendorMessages() {
        XCTAssertEqual(Transport(hidName: "USB"), .usb)
        XCTAssertEqual(Transport(hidName: "Bluetooth Low Energy"), .bluetooth)
        XCTAssertNil(Transport(hidName: "Other"))
        var wire = WireDecoder()
        let message = frame(#"{"m":"v.oai.hid","p":{"k":"AG02","act":1}}"#)
        XCTAssertEqual(wire.receive(message, reportID: 6), [.edge(route: "KV_OAI_AG02", down: true)])
    }
}
