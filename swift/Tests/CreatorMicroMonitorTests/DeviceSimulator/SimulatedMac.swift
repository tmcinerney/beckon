import BeckonActions
import CoreGraphics
import Foundation
import os
import RexFocus
import XCTest
@testable import CreatorMicroMonitor
@testable import AppActivation

/// Only the Rex process boundary is substituted. The action provider, review,
/// activity sampling and conversion to RGB are the ones used by the app.
@MainActor
final class VirtualRex: RexActivityReading {
    let recorder: RecordingRexClient
    var selected = PinnedFixture.one
    var firstPhase: ActionActivity.Phase = .done
    var secondPhase: ActionActivity.Phase = .waiting
    var emptySamples = 0
    private(set) var samples = 0

    init(recorder: RecordingRexClient) { self.recorder = recorder }

    func discover() async throws -> RexCatalog { try await recorder.discover() }

    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        let result = try await recorder.focus(target, in: client)
        selected = target
        return result
    }

    func activitySource(for client: RexClient) throws -> ActionActivitySource {
        XCTAssertEqual(client, recorder.client)
        return ActionActivitySource { [self] references in
            samples += 1
            if samples <= emptySamples { return [:] }
            let one = PinnedFixture.one.reference, two = PinnedFixture.two.reference
            XCTAssertEqual(references, [one, two])
            return [one: .init(phase: firstPhase, focused: selected.reference == one),
                    two: .init(phase: secondPhase, focused: selected.reference == two)]
        }
    }
}

@MainActor
final class SimulatedMac {
    let rex = RecordingRexClient()
    lazy var virtualRex = VirtualRex(recorder: rex)
    var foreground = OSAllocatedUnfairLock<FocusIdentity?>(initialState: app(4))
    private(set) var activations: [FocusIdentity] = []
    private(set) var activatedAt: ContinuousClock.Instant?
    var access = true
    private(set) var events: [CGEvent] = []
    var receiveEvent: ((CGEvent) -> Void)?
    var alternateShortcut = false

    func shortcut() throws -> ActionChoice {
        try HeldShortcutActions.choice(keyCode: 2, modifiers: alternateShortcut
            ? [.control, .shift, .command] : [.control, .option, .command])
    }

    static func app(_ number: Int) -> FocusIdentity {
        .init(bundleID: "example.app\(number)", path: nil, pid: Int32(100 + number))
    }

    var workspace: LayerAppWorkspace {
        LayerAppWorkspace(frontmost: { self.foreground.withLock { $0 } }, running: { bundle in
            (2...4).map(Self.app).filter { $0.bundleID == bundle }
        }, activate: { target in
            self.activatedAt = .now
            self.activations.append(target)
            self.foreground.withLock { $0 = target }
            return true
        })
    }

    func globalKeyboard() -> HeldShortcutActions {
        HeldShortcutActions(keyboard: .init(canPost: { self.access }, secure: { false }, busy: { _ in false },
                                           prepare: { chord in
            // Construct the real key pair. Never post it to the session.
            try GlobalKeyboard.paired(chord) { event in
                self.events.append(event)
                self.receiveEvent?(event)
            }
        }))
    }
}
