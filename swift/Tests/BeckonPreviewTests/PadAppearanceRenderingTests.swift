import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PadAppearanceRenderingTests: XCTestCase {
    private func render(_ view: some View, side: CGFloat = 400) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.frame(width: side, height: side))
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
    }

    private func pixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
        try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }

    func testOnlyFrostedFacesTransmitTheSavedOrPreviewedBacklight() throws {
        let controls = ControlLayoutPresentation(layer: nil, caps: [try XCTUnwrap(KeyPair(11, 12))])
        func sample(_ finish: CapFinish, light: LightingTrial.Choice) throws -> NSColor {
            var appearance = PadAppearance()
            appearance.defaultFinish = .black
            appearance.set(finish, for: try XCTUnwrap(CapPosition(controls[.key(12)])))
            let pad = KeypadView(session: MonitorSession(), position: DailySetupFixture.layer,
                                 selection: .constant(.key(2)), controls: controls,
                                 trial: LightingTrial(zone: .backlight, choice: light, brightness: 1))
            // Host the real buttons in a window so keyboard focus is available.
            let screen = OffscreenWindow(pad.environment(\.padAppearance, appearance),
                                         size: .init(width: 400, height: 400))
            defer { screen.close() }
            let image = try screen.bitmap()
            let center = controls[.key(11)].center(side: 400, pitch: 400 * 0.184)
            let scale = CGFloat(image.pixelsWide) / 400
            // Inside the wide cap, away from the legend, bevel and status marks.
            return try pixel(image, Int((center.x + 40) * scale), Int(center.y * scale))
        }
        for finish in CapFinish.allCases {
            let unlit = try sample(finish, light: .off)
            let lit = try sample(finish, light: .style(.effect(.solid)))
            if finish == .frosted {
                XCTAssertGreaterThan(lit.blueComponent, unlit.blueComponent + 0.1)
                XCTAssertGreaterThan(lit.blueComponent, lit.redComponent + 0.15)
            } else {
                XCTAssertEqual(lit.blueComponent, unlit.blueComponent, accuracy: 0.02)
                XCTAssertEqual(lit.greenComponent, unlit.greenComponent, accuracy: 0.02)
                XCTAssertEqual(lit.redComponent, unlit.redComponent, accuracy: 0.02)
            }
        }
    }

    func testFrostedFrameDiffusesTheUnderglowWithoutTintingTheInnerPlate() throws {
        let light = try XCTUnwrap(LightPattern(style: .effect(.solid), rgb: 0xff0000, brightness: 1, speed: 0))
        for shell in [PadAppearance.Shell.white, .black] {
            func image(frosted: Bool) throws -> NSBitmapImageRep {
                var appearance = PadAppearance()
                appearance.shell = shell
                appearance.frostedFrame = frosted
                return try render(PadHousing(side: 400, underglow: light).environment(\.padAppearance, appearance))
            }
            let standard = try image(frosted: false)
            let frosted = try image(frosted: true)
            let rim = try pixel(frosted, 12, 200)
            let normal = try pixel(standard, 12, 200)
            XCTAssertGreaterThan(rim.redComponent - rim.greenComponent, normal.redComponent - normal.greenComponent + 0.3)
            let inner = try pixel(frosted, 200, 200)
            XCTAssertEqual(inner.greenComponent, try pixel(standard, 200, 200).greenComponent, accuracy: 0.01)
        }
    }

    func testOpaqueHeldCapKeepsItsFaceAndShowsRedFeedbackAtTheEdge() throws {
        for finish in [CapFinish.white, .black] {
            let surface = KeycapSurface(finish: finish, side: 80, press: .red)
            let image = try render(surface, side: 80)
            let edge = try pixel(image, 2, 40)
            let face = try pixel(image, 40, 40)
            XCTAssertGreaterThan(edge.redComponent, edge.greenComponent + 0.6)
            XCTAssertEqual(face.redComponent, face.greenComponent, accuracy: 0.05)
        }
    }
}
