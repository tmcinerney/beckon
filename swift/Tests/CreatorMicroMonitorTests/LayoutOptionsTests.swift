import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class LayoutOptionsTests: XCTestCase {
    private let mics = KeyPair(11, 12)!
    private let top = KeyPair(1, 2)!

    func testMergeAndSplitApplyAcrossLayersWithoutChangingTheirBindings() throws {
        var draft = PadPreferences.initial
        XCTAssertEqual(draft.caps, [mics])
        XCTAssertFalse(draft.followApplications)
        XCTAssertFalse(draft.setWide(KeyPair(12, 13)!, enabled: true))
        let layout = try Fixture.layout()
        XCTAssertTrue(draft.setWide(top, enabled: true))
        XCTAssertEqual(draft.resolvedJoins(for: layout), [Fixture.first: [top], Fixture.second: [top]])
        draft.setWide(mics, enabled: false)
        XCTAssertEqual(draft.caps, [top])
        XCTAssertTrue(draft.setWide(KeyPair(8, 11)!, enabled: true))
        XCTAssertEqual(draft.caps.last?.vertical, true)
        XCTAssertTrue(draft.setWide(top, enabled: false))
        XCTAssertTrue(draft.resolvedJoins(for: layout).isEmpty)
        XCTAssertEqual(layout[Fixture.first]?.keys.first?.route, "SA_1")
        XCTAssertEqual(layout[Fixture.second]?.keys.first?.route, "SA_2")
    }

    func testOnlyLayersWithDistinctAPISignalsCanCountTheMergedKey() throws {
        var draft = PadPreferences.initial
        let shared = try Fixture.layout(shared: true)
        draft.setWide(top, enabled: true)
        XCTAssertEqual(shared[Fixture.first]?.rehearsalEligibility(for: 2),
                       .sharedRoute(key: 2, route: "SA_1", otherKey: 1))
        XCTAssertEqual(shared[Fixture.second]?.rehearsalEligibility(for: 3), .vendorIntegration(key: 3))
        XCTAssertEqual(shared[Fixture.second]?.canObserve(3), true)
        XCTAssertEqual(draft.resolvedJoins(for: shared), [Fixture.second: [top]])
        XCTAssertTrue(draft.resolvedJoins(for: nil).isEmpty)
    }

    func testUnreviewedLinksPauseWhileCapsKeepTheirPhysicalPositions() throws {
        var draft = PadPreferences.initial
        let layout = try Fixture.layout()
        let changed = try InputLayout(keymap: Fixture.keymap() + Data([32]), actions: Fixture.actions)
        draft.setFollowing(true, layout: layout)
        XCTAssertTrue(draft.needsReview(for: changed))
        draft.setFollowing(true, layout: changed)
        XCTAssertEqual(draft.layoutRevision, layout.revision)
        draft.clearLayerSettings()
        XCTAssertEqual(draft, .initial)
        draft.setFollowing(true, layout: changed)
        XCTAssertEqual(draft.layoutRevision, changed.revision)
    }

    func testCornerAndSideNeighborsDoNotWrapAround() {
        XCTAssertEqual(KeyPair.neighbours(of: 11), [KeyPair(8, 11)!, mics])
        XCTAssertEqual(KeyPair.neighbours(of: 13), [KeyPair(10, 13)!, KeyPair(12, 13)!])
        XCTAssertEqual(KeyPair.neighbours(of: 1), [top, KeyPair(1, 4)!])
    }
}
