import AppKit
import BeckonActions
import SwiftUI
import XCTest
import RexFocus
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PreviewRex: RexActivityReading {
    private(set) var focused: [RexTarget] = []
    var unavailable = false
    let destinations: [RexTarget]

    init(programs: [String] = ["example-agent", "demo-agent", "another-agent"]) {
        destinations = programs.enumerated().map { index, name in
            RexTarget(hostID: "11111111-aaaa-1111-1111-111111111111",
                      sessionID: "session:22222222-2222-2222-bbbb-222222222222",
                      windowID: "window:33333333-3333-3333-3333-333333333333",
                      blockID: "block:44444444-4444-4444-4444-44444444444\(index)", program: name)
        }
    }

    func discover() async throws -> RexCatalog {
        if unavailable { throw RexProblem.unavailable }
        return RexCatalog(client: .init(id: "client:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", pid: 456),
                   panes: destinations.map {
            RexPane(target: $0, session: "Development", window: "Window 12345678", state: "done", focused: false)
        })
    }

    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        focused.append(target)
        return .frontmost
    }

    func activitySource(for client: RexClient) throws -> ActionActivitySource {
        ActionActivitySource { [self] keys in
            let current = (focused.last ?? destinations[0]).reference
            return Dictionary(uniqueKeysWithValues: keys.map {
                ($0, ActionActivity(phase: .done, focused: $0 == current))
            })
        }
    }
}

@MainActor
private final class PreviewDocuments: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage)
    }
    let id = ActionID(rawValue: "fixture.document")!
    let name = "Open document"
    let disclosure = "A tap opens the selected document."
    let emptyMessage = "No documents are available."
    let title = "Example notes"
    let documentID = "notes-42"
    private(set) var opened: [String] = []

    var reference: ActionReference { .init(action: id, parameters: ["documentID": documentID]) }

    func title(for target: ActionReference) -> String? {
        target == reference ? title : nil
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        [AvailableAction(id: reference, detail: "Workspace notes", state: "ready", help: "Open workspace notes") {
            self.opened.append(self.documentID)
            return .completed
        }]
    }
}

@MainActor
final class BindingWindowTests: XCTestCase, OffscreenControls {
    func testSubmissionFeedbackIsDistinctFromCompletionAndHeldShortcut() {
        let name = "Release review"
        func feedback(_ result: BindingService.Result) -> String? {
            BindingPresentation(positions: [], result: result, active: nil, layout: nil,
                                configured: true, canReview: true).feedback
        }
        XCTAssertEqual(feedback(.submitted(name)), "Request submitted · Release review")
        XCTAssertEqual(feedback(.completed(name)), "Completed · Release review")
        XCTAssertEqual(feedback(.holding(name)), "Shortcut held · Release review")
        XCTAssertEqual(feedback(.released(name)), "Shortcut released · Release review")
    }

    private func press(_ label: String, in view: NSView) throws {
        func buttons(_ item: AnyObject, depth: Int) -> [AnyObject] {
            if item.accessibilityRole?() == .button { return [item] }
            guard depth < 7 else { return [] }
            return (item.accessibilityChildren?() ?? []).flatMap { buttons($0 as AnyObject, depth: depth + 1) }
        }
        let all = buttons(view, depth: 0)
        let matches = all.filter { $0.accessibilityLabel?() == label }
        let button = try XCTUnwrap(matches.first, "\(label) in \(all.compactMap { $0.accessibilityLabel?() })")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
    }

    private func staticText(in view: NSView) -> [String] {
        func labels(_ node: AnyObject, depth: Int) -> [String] {
            if node.accessibilityRole?() == .staticText {
                let value: String? = node.accessibilityValue?()
                return [node.accessibilityLabel?(), value].compactMap { $0 }
            }
            guard depth < 7 else { return [] }
            return (node.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject, depth: depth + 1) }
        }
        return labels(view, depth: 0)
    }

    func testReviewExplainsMissingClientOnceAndKeepsOtherActionsAvailable() async throws {
        let rex = PreviewRex()
        let documents = PreviewDocuments()
        let fixture = try PreviewFixture(rex: rex, otherProviders: [documents])
        defer { fixture.remove() }
        var draft = PadPreferences.initial
        let layer = PreviewFixture.first
        for (key, target) in [(1, rex.destinations[0].reference), (7, documents.reference)] {
            XCTAssertTrue(draft.bind(target, to: .init(position: layer, number: key), in: fixture.layout))
        }
        _ = try fixture.store.save(draft, replacing: fixture.store.load())
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        rex.unavailable = true
        let review = OffscreenWindow(ReviewBindings(monitor: monitor, close: {}).environment(\.accessibilityEnabled, true))
        defer { review.close() }
        try await review.settle()
        let texts = staticText(in: review.host)
        XCTAssertTrue(texts.contains { $0.contains(RexProblem.unavailable.localizedDescription) })
        XCTAssertFalse(texts.contains { $0.contains(RexActions(rex).disclosure) })
        XCTAssertTrue(texts.contains { $0.contains(documents.disclosure) })
        try await review.keyEquivalent("\r", keyCode: 36)
        XCTAssertFalse(monitor.bindings.enabled, "Return should not approve an incomplete set")
        try press("Enable 1 available binding", in: review.host)
        try await review.settle()
        XCTAssertEqual(monitor.bindings.active.map(\.id.number), [7])
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertTrue(documents.opened.isEmpty)
    }

    func testAssignAndEnableTwoProvidersThenTapWithWindowClosedAndPauseInMenu() async throws {
        let rex = PreviewRex()
        let documents = PreviewDocuments()
        let fixture = try PreviewFixture(rex: rex, otherProviders: [documents])
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        let sheet = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                    size: .init(width: 778, height: 576))
        defer { sheet.close() }
        try await sheet.settle()
        try press("Edit binding for key 1", in: sheet.host)
        try await sheet.settle()
        try press("Assign \(rex.destinations[0].title)", in: sheet.host)
        try await sheet.settle()
        XCTAssertTrue(monitor.preferences.bindings.isEmpty)
        try await submitSettings(.returnKey, in: sheet, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        try press("Cancel", in: sheet.host)
        try await sheet.settle()
        try press("Key 7", in: sheet.host)
        try await sheet.settle()
        try press("Edit binding for key 7", in: sheet.host)
        try await sheet.settle()
        try press("Assign \(documents.title)", in: sheet.host)
        try await sheet.settle()
        XCTAssertEqual(monitor.preferences.bindings.count, 1)
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertTrue(documents.opened.isEmpty)
        try await submitSettings(.returnKey, in: sheet, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        try press("Cancel", in: sheet.host)
        try await sheet.settle()
        let saved = try fixture.store.load().preferences.bindings
        XCTAssertEqual(saved.first { $0.id.number == 1 }?.target, rex.destinations[0].reference)
        XCTAssertEqual(saved.first { $0.id.number == 7 }?.target, documents.reference)
        XCTAssertFalse(monitor.bindings.enabled)
        let delegate = PreviewDelegate(monitor: monitor)
        let menu = delegate.serviceMenu
        let pause = try XCTUnwrap(menu.item(withTitle: "Pause bindings"))
        XCTAssertTrue(pause.isHidden)
        let review = OffscreenWindow(ReviewBindings(monitor: monitor, close: {}).environment(\.accessibilityEnabled, true))
        defer { review.close() }
        try await review.settle()
        let reviewTexts = staticText(in: review.host)
        for expected in [rex.destinations[0].title, documents.title, RexActions(rex).disclosure, documents.disclosure] {
            XCTAssertTrue(reviewTexts.contains { $0.contains(expected) }, "Missing '\(expected)' in \(reviewTexts)")
        }
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertTrue(documents.opened.isEmpty)
        try await review.keyEquivalent("\r", keyCode: 36)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        XCTAssertFalse(pause.isHidden)
        XCTAssertTrue(rex.focused.isEmpty)
        let window = OffscreenWindow(PreviewWindow(monitor: monitor))
        window.window.delegate = delegate
        try await window.settle()
        window.close()
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 100, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 260, .ready, false))
        await monitor.bindings.job?.value
        XCTAssertEqual(rex.focused, [rex.destinations[0]])
        XCTAssertTrue(documents.opened.isEmpty)

        monitor.receive(.activity(1, .edge(route: "SA_4", down: true), 350, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_4", down: false), 495, .ready, false))
        await monitor.bindings.job?.value
        XCTAssertEqual(documents.opened, [documents.documentID])
        XCTAssertEqual(rex.focused, [rex.destinations[0]])
        let feedback = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(7))
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 576), style: .titled)
        defer { feedback.close() }
        try await feedback.settle()
        XCTAssertTrue(staticText(in: feedback.host).contains { $0.contains("Completed · \(documents.title)") })

        menu.performActionForItem(at: menu.index(of: pause))
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(monitor.session.link.running)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testChoosingAnotherKeyAndCancellingDoesNotRunOrSave() async throws {
        let rex = PreviewRex()
        let fixture = try PreviewFixture(rex: rex)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        let sheet = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                    size: .init(width: 778, height: 576))
        defer { sheet.close() }
        try await sheet.settle()
        try press("Key 7", in: sheet.host)
        try await sheet.settle()
        try press("Edit binding for key 7", in: sheet.host)
        try await sheet.settle()
        try press("Assign \(rex.destinations[1].title)", in: sheet.host)
        try await sheet.settle()
        try press("Remove binding for Key 7", in: sheet.host)
        try await sheet.settle()
        try press("Assign \(rex.destinations[0].title)", in: sheet.host)
        try await sheet.keyEquivalent("\u{1b}", keyCode: 53)
        XCTAssertFalse(monitor.editing)
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }
}
