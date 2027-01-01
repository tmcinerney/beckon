import XCTest
@testable import CreatorMicroMonitor

final class HeldAdmissionTests: XCTestCase {
    private func admit(_ changes: [(Int, Bool)], allowed: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let f = try DeviceFixture()
        try f.ready()
        let revision = try Fixture.layout().revision
        let hold = LiveActionCheck(connection: 1, position: Fixture.first, revision: revision,
                                   heldRoutes: ["SA_1", "SA_2"])
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        let check = try XCTUnwrap(f.session.prepareAction(hold))
        for (id, down) in changes {
            f.receive(#"{"m":"kb.sa","p":{"sa":\#(id),"act":\#(down ? 1 : 0)}}"#)
        }
        XCTAssertEqual(f.session.permitsAction(hold, check: check, revision: revision), allowed,
                       file: file, line: line)
        XCTAssertEqual(f.driver.writes.count, 1)
    }

    func testSameCapCanRollBetweenSidesAcrossFileRead() throws {
        try admit([(2, true)], allowed: true)
        try admit([(2, true), (1, false)], allowed: true)
        try admit([(2, true), (1, false), (1, true), (2, false)], allowed: true)
    }

    func testReleasedAndRepressedOrOverlappingContactsCannotReviveAdmission() throws {
        try admit([(1, true)], allowed: false)
        try admit([(2, true), (1, true)], allowed: false)
        try admit([(1, false), (2, true)], allowed: false)
        try admit([(2, true), (2, false), (1, false), (1, true)], allowed: false)
        try admit([(3, true), (3, false)], allowed: false)
        try admit([(2, true), (1, false), (2, false)], allowed: false)
    }

    func testHeldPermitCannotBeRedeemedForAnotherCapOrLayerCheck() throws {
        let f = try DeviceFixture()
        try f.ready()
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        let revision = try Fixture.layout().revision
        let held = LiveActionCheck(connection: 1, position: Fixture.first, revision: revision, heldRoutes: ["SA_1"])
        let check = try XCTUnwrap(f.session.prepareAction(held))
        var changed = held
        changed.heldRoutes.insert("SA_2")
        XCTAssertFalse(f.session.permitsAction(changed, check: check, revision: revision))
    }
}
