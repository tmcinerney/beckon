import AppKit
import CreatorMicroMonitor
import SwiftUI
import XCTest

enum SettingsSubmission {
    case save, saveAndReview, returnKey
}

@MainActor
protocol OffscreenControls {}

extension OffscreenControls {
    /// A successful save closes the editor after publishing preferences and requesting any review.
    /// Keep rejected submissions separate so those tests can assert that the editor stays open.
    func submitSettings(_ action: SettingsSubmission, in window: OffscreenWindow<some View>,
                        monitor: PadMonitor, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertTrue(monitor.editing, file: file, line: line)
        switch action {
        case .save: try await press("Save", .button, in: window)
        case .saveAndReview: try await press("Save & Review…", .button, in: window)
        case .returnKey: try await window.keyEquivalent("\r", keyCode: 36)
        }
        try await window.waitUntil("the settings editor to close after saving", file: file, line: line) {
            !monitor.editing && !monitor.settingsBusy
        }
    }

    func waitForControl(_ label: String, _ role: NSAccessibility.Role,
                        in window: OffscreenWindow<some View>) async throws {
        try await window.waitUntil(label) {
            nodes(in: window.host).contains { $0.accessibilityRole?() == role && $0.accessibilityLabel?() == label }
        }
    }

    func press(_ label: String, _ role: NSAccessibility.Role, in window: OffscreenWindow<some View>) async throws {
        let node = try control(label, role, window.host)
        XCTAssertEqual(node.isAccessibilityEnabled?(), true, label)
        XCTAssertEqual(node.accessibilityPerformPress?(), true, label)
        try await window.settle()
    }

    func control(_ label: String, _ role: NSAccessibility.Role, _ view: NSView) throws -> AnyObject {
        let matches = nodes(in: view).filter { $0.accessibilityRole?() == role && $0.accessibilityLabel?() == label }
        XCTAssertEqual(matches.count, 1, "Expected a single \(label)")
        return try XCTUnwrap(matches.first, label)
    }

    func text(in view: NSView) -> [String] {
        nodes(in: view).flatMap { node -> [String] in
            let label: String? = node.accessibilityLabel?()
            if node.accessibilityRole?() == .staticText {
                let value: String? = node.accessibilityValue?()
                return [label, value].compactMap { $0 }
            }
            return [label].compactMap { $0 }
        }
    }

    func nodes(in view: NSView) -> [AnyObject] {
        func visit(_ node: AnyObject, depth: Int) -> [AnyObject] {
            guard depth < 9 else { return [node] }
            return [node] + (node.accessibilityChildren?() ?? []).flatMap { visit($0 as AnyObject, depth: depth + 1) }
        }
        return visit(view, depth: 0)
    }
}

extension OffscreenWindow {
    /// A rendered frame can precede the result of discovery or a saved binding's revalidation.
    func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                   _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    func bitmap() throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// Only generated fixture windows are captured. No user windows, screen
    /// recording permission, hardware access or active session are required.
    func captureFixture(_ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["BECKON_FIXTURE_IMAGES"],
              directory.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name + ".png")
        let image = try bitmap()
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }
}
