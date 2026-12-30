import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class DeviceWriteGuardTests: XCTestCase {
    func testControllerAppearingAfterOpenBlocksInitialStatusWrite() throws {
        let f = try DeviceFixture()
        f.session.start()
        XCTAssertEqual(f.driver.opens, 1)
        f.otherController = true
        f.attach()
        XCTAssertTrue(f.driver.writes.isEmpty)
        XCTAssertFalse(f.lifetime.active)
        guard case .link(.otherController)? = f.messages.last else {
            return XCTFail("Expected active controller status")
        }
    }

    func testMissingCacheBlocksStatusAndSensorCannotEnableSelection() throws {
        let f = try DeviceFixture()
        try FileManager.default.removeItem(at: f.cache)
        f.session.start()
        f.attach()
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
        f.select()
        XCTAssertTrue(f.driver.writes.isEmpty)
        XCTAssertTrue(f.jobs.isEmpty)
    }

    func testCacheInvalidationBlocksWritesUntilReconnect() throws {
        for remove in [true, false] {
            let f = try DeviceFixture()
            try f.ready()
            let keymap = f.cache.appendingPathComponent("keymap.json")
            if remove {
                try FileManager.default.removeItem(at: keymap)
            } else {
                try Fixture.keymap(shared: true).write(to: keymap, options: .atomic)
            }
            f.select()
            XCTAssertTrue(f.jobs.isEmpty)
            XCTAssertEqual(f.driver.writes.count, 1)
            XCTAssertFalse(f.session.checkEnvironment())

            try Fixture.keymap().write(to: keymap, options: .atomic)
            f.receive(#"{"m":"kb.pl","p":{"p":0,"l":1}}"#)
            f.select()
            XCTAssertTrue(f.jobs.isEmpty)
            XCTAssertEqual(f.driver.writes.count, 1)
            XCTAssertFalse(f.session.checkEnvironment())

            f.driver.input?(.removed(1))
            f.attach()
            XCTAssertEqual(f.driver.writes.count, 2)
            try f.reply()
            f.select(token: 3)
            let check = try f.check()
            f.session.finish(check, revision: check.readRevision())
            XCTAssertEqual(f.driver.writes.count, 3)
        }
    }
}
