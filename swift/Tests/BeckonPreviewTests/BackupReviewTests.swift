import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class BackupReviewTests: XCTestCase, OffscreenControls {
    // Foundation may shorten a temporary directory to /var. The backup
    // picker requires a physical path and refuses symlink ancestors.
    private func location(in fixture: DailySetupFixture) throws -> URL {
        let path = try XCTUnwrap(realpath(fixture.base.root.path, nil))
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    func testRestoreReplacesOnlyTheReviewedDraftAndNeverEnablesActions() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let saved = fixture.monitor.preferences
        let backup = try location(in: fixture).appending(path: "Before upgrade.json")
        try SettingsBackup.export(saved, to: backup, protecting: fixture.monitor.settingsURL)
        var draft = saved
        let choices = try await fixture.choices()
        let plan = LayerSetup(layout: fixture.layout, position: DailySetupFixture.layer, preferences: saved, groups: choices)
        draft = try XCTUnwrap(plan.applying([DailySetupFixture.mic], lightKeys: true, in: fixture.layout, to: saved))
        let initial = draft
        let review = try SettingsBackup.prepareRestore(from: backup, replacing: draft, layout: fixture.layout)
        var restores = 0
        var closed = 0
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let dialog = BackupReview(name: backup.lastPathComponent, restore: review, draft: binding, layout: fixture.layout,
                                  canEdit: true, didRestore: { restores += 1 }, close: { closed += 1 })
        let window = OffscreenWindow(dialog.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 460, height: 290))
        defer { window.close() }
        try await window.settle()
        let labels = text(in: window.host)
        for item in ["Before upgrade.json", "1 removed", "Lighting options will change.", "This only replaces the draft"] {
            XCTAssertTrue(labels.contains { $0.contains(item) }, "Missing \(item)")
        }
        try window.captureFixture("Restore")
        XCTAssertEqual(draft, initial)
        // A change after the sheet was rendered must still invalidate Replace.
        draft.setFocusing(false, layout: fixture.layout)
        try await press("Replace Draft", .button, in: window)
        XCTAssertEqual(closed, 0)
        XCTAssertEqual(restores, 0)
        XCTAssertFalse(draft.focusLinkedApplications)
        draft = initial
        try await press("Replace Draft", .button, in: window)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(restores, 1)
        XCTAssertEqual(draft, saved)
        XCTAssertFalse(fixture.monitor.bindings.enabled)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
        XCTAssertTrue(fixture.voice.events.isEmpty)
    }

    func testCancelOrUnavailableLayoutLeavesDraftAndSavedFileAlone() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let store = fixture.base.store
        let initial = try store.load()
        let backup = try location(in: fixture).appending(path: "Different caps.json")
        var next = initial.preferences
        next.setFocusing(false, layout: fixture.layout)
        next.wideCaps = []
        try SettingsBackup.export(next, to: backup, protecting: fixture.monitor.settingsURL)
        let restore = try SettingsBackup.prepareRestore(from: backup, replacing: initial.preferences, layout: fixture.layout)
        for changed in [false, true] {
            var draft = initial.preferences
            var closed = false
            let dialog = BackupReview(name: backup.lastPathComponent, restore: restore,
                                      draft: .init(get: { draft }, set: { draft = $0 }),
                                      layout: changed ? nil : fixture.layout, canEdit: true,
                                      didRestore: { XCTFail() }, close: { closed = true })
            let window = OffscreenWindow(dialog.environment(\.accessibilityEnabled, true))
            defer { window.close() }
            try await window.settle()
            let labels = text(in: window.host)
            for item in ["Bindings are unchanged.", "App linking options will change.", "Wide key layout will change."] {
                XCTAssertTrue(labels.contains { $0.contains(item) })
            }
            XCTAssertEqual(try control("Replace Draft", .button, window.host).isAccessibilityEnabled?(), !changed)
            try await press("Cancel", .button, in: window)
            XCTAssertTrue(closed)
            XCTAssertEqual(draft, initial.preferences)
            XCTAssertEqual(try store.load(), initial)
        }
    }
}
