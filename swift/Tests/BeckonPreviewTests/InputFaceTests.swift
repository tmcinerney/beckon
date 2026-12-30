import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

final class InputFaceTests: XCTestCase {
    @MainActor
    func testMappedSystemImagesAreAvailable() {
        for name in Set(KeyLegend.symbolNames.values) {
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
        }
    }

    func testSavedUnderglowLightsTheRingWhenTheKeyLightsAreOff() throws {
        let lighting = try layer().lighting
        XCTAssertEqual(lighting.underglow.pattern, LightPattern(style: .effect(.breath), rgb: 0xff00c6, brightness: 0.82, speed: 0.5))
        XCTAssertNil(lighting.backlight.pattern)
        XCTAssertNotNil(lighting.underglow.pattern?.ring(at: 0))
        XCTAssertNil(lighting.backlight.pattern?.ring(at: 0))
        XCTAssertNil(PadLightingZone.unknown.pattern?.ring(at: 0))
    }

    @MainActor
    func testRenderedDiffuserAndOutsideGlowAreBothLitWithKeyLightsOff() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        func housing(_ light: PadLightingZone, at time: TimeInterval = 0) throws -> NSBitmapImageRep {
            let panel = PadHousing(side: 300, underglow: light.pattern, elapsed: time)
                .frame(width: 300, height: 300).padding(30).background(.black)
            let renderer = ImageRenderer(content: panel)
            renderer.scale = 1
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        // Sample narrow bands either side of the left rim, away from the
        // controls. Use relative color to tolerate antialiasing differences.
        func magenta(_ image: NSBitmapImageRep, at xs: ClosedRange<Int>) throws -> CGFloat {
            try xs.map { x in
                let rgb = try XCTUnwrap(image.colorAt(x: x, y: 160)?.usingColorSpace(.sRGB))
                return min(rgb.redComponent, rgb.blueComponent) - rgb.greenComponent
            }.max() ?? 0
        }
        let dark = try housing(.off)
        let breath = try layer().lighting.underglow
        let lit = try housing(breath)
        let low = try housing(breath, at: XCTUnwrap(breath.pattern).period / 2)
        for band in [20...28, 46...51] {
            XCTAssertGreaterThan(try magenta(lit, at: band), try magenta(dark, at: band) + 0.05,
                                 "Missing lighting in \(band)")
            XCTAssertGreaterThan(try magenta(lit, at: band), try magenta(low, at: band) + 0.04,
                                 "Breath must animate both shimmer bands at \(band)")
        }
    }

    @MainActor
    func testCustomKeyArtworkRendersDistinctVisibleShapes() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        func render(_ artwork: FaceArtwork) throws -> Data {
            let renderer = ImageRenderer(content: ArtworkView(artwork: artwork)
                .foregroundStyle(.white).frame(width: 64, height: 64))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let ink = stride(from: 0, to: 64, by: 2).reduce(0) { count, x in
                count + (0..<64).filter { y in (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }.count
            }
            XCTAssertGreaterThan(ink, 50)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        XCTAssertNotEqual(try render(.search), try render(.robot))
    }

    @MainActor
    func testChatGPTReferencesAreMarkedAsDefaultsAndFollowCodesRatherThanPositions() throws {
        let map = Data("""
            {"profiles":[{"layers":[{"name":"Renamed","layout":{"keymap":[
            ["KV_OAI_ACT08","KV_OAI_AG04"],["KV_OAI_AG06","KC_G","KC_NONE","KV_OAI_ACT12"],
            ["KV_OAI_ACT06","KV_OAI_ACT07","KV_OAI_ACT09","KV_OAI_ACT99"],
            ["KV_OAI_ACT10","KV_OAI_ACT11","KC_ENTER"]]}}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Data(#"{"smartActions":{}}"#.utf8))
        let layer = try XCTUnwrap(layout.profiles.first?.first)
        let faces = layer.keys.indices.map { ControlPresentation(.key($0 + 1), layer: layer).legends[0] }
        XCTAssertEqual(faces[0].symbol, "xmark.circle")
        XCTAssertEqual(faces[1].title, "5")
        XCTAssertEqual(faces[2].title, "AG06")
        XCTAssertEqual(faces[5].symbol, "paperplane")
        XCTAssertEqual(faces[6].symbol, "bolt")
        XCTAssertEqual(faces[7].symbol, "checkmark.circle")
        XCTAssertEqual(faces[8].symbol, "arrow.triangle.branch")
        XCTAssertEqual(faces[9].title, "ACT99")
        let cap = ControlPresentation(.key(11), layer: layer, pair: try XCTUnwrap(KeyPair(11, 12)))
        XCTAssertEqual(cap.legends.map(\.symbol), ["mic"])
        XCTAssertTrue(cap.accessibilityValue(pressed: false).contains("ChatGPT default"))
        XCTAssertEqual(cap.name, "Push to talk")
        XCTAssertTrue(cap.help.contains(cap.detail))
        XCTAssertEqual(faces[11].title, "ACT11", "Split mode has no known second assignment")
        XCTAssertFalse(layer.canObserve(try XCTUnwrap(cap.pair)))
    }

    func testOnlyTwoDistinctVendorCodesCanDescribeTheWideMicrophone() throws {
        let map = Data("""
            {"profiles":[{"layers":[{"name":"Custom","layout":{"keymap":[
            ["KV_OAI_ACT10 + ACT11","KV_OAI_ACT10"],["KC_C","KC_G","KC_NONE","KC_A"],
            ["KC_C","KC_G","KC_NONE","KC_A"],["KV_OAI_ACT10","KV_OAI_ACT11","KC_ENTER"]]}}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: map, actions: Data(#"{"smartActions":{}}"#.utf8))
        let keys = try XCTUnwrap(layout.profiles.first?.first?.keys)
        XCTAssertNil(VendorLegend([keys[0]]))
        XCTAssertNil(VendorLegend([keys[10], keys[10]]))
        XCTAssertNil(VendorLegend([keys[11], keys[10]]))
        XCTAssertEqual(VendorLegend([keys[10], keys[11]])?.name, "Push to talk")
    }

    private func layer() throws -> PadLayer {
        let map = Data("""
            {"macros":[{"id":10,"name":"Search","icon":"icon-circle-xmark-fas"},
                       {"id":11,"name":"Approve","icon":123}],
             "multiActions":[{"id":3,"name":"Expand","icon":"icon-list-fas"}],
             "profiles":[{"layers":[{"name":"Any",
               "lights":{"underglow":{"effect":"breath","color":16711878,"brightness":0.82},
                         "backlight":{"effect":"off","color":0,"brightness":1}},
               "layout":{"keymap":[["SA_1","SA_2"],["KA_A10","KA_M3","KA_A11","SA_3"],
                        ["KC_F2","KC_NONE","SA_4","SA_5"],["SA_6","SA_7","KC_ENT"]]}}]}]}
            """.utf8)
        let actions = Data("""
            {"smartActions":{
              "SA_1":{"type":"API","name":"Search","icon":"icon-5-fas","payload":{"id":"test.slot"}},
              "SA_2":{"type":"API","name":"Send","icon":"icon-house-far"},
              "SA_3":{"type":"API","name":"Start","icon":"icon-searchengin-fab"},
              "SA_4":{"type":"API","name":"Search","icon":"icon-something-new-far"},
              "SA_5":{"type":"API","name":"Tab","icon":{"id":"bad"}},
              "SA_6":{"type":"API","name":"Talk left","icon":"icon-microphone-lines-fas","payload":{"id":"sample.a"}},
              "SA_7":{"type":"API","name":"Talk right","icon":"icon-microphone-lines-fas","payload":{"id":"sample.b"}}
            }}
            """.utf8)
        return try XCTUnwrap(try InputLayout(keymap: map, actions: actions).profiles.first?.first)
    }

    func testSavedIconsOverrideNamesForSmartActionsMacrosAndMultiActions() throws {
        let saved = try layer()
        let keys = saved.keys.indices.map { ControlPresentation(.key($0 + 1), layer: saved).legends[0] }
        XCTAssertEqual(keys[0].title, "5")
        XCTAssertNil(keys[0].symbol)
        XCTAssertEqual(keys[1].symbol, "house")
        XCTAssertEqual(keys[2].symbol, "xmark.circle.fill")
        XCTAssertEqual(keys[3].symbol, "list.bullet")
        XCTAssertEqual(keys[5].symbol, "magnifyingglass")
        XCTAssertEqual(saved.keys[0].name, "Search")
        XCTAssertEqual(saved.keys[0].route, "SA_1")
        XCTAssertEqual(saved.keys[0].detail, "test.slot")
        XCTAssertEqual(keys[4].title, "Approve")
        XCTAssertEqual(keys[6].title, "F2")
        XCTAssertEqual(keys[7].title, "—")
        XCTAssertEqual(keys[8].title, "Search")
        XCTAssertEqual(keys[9].title, "Tab")
    }

    @MainActor
    func testWideKeyUsesOneSharedIconAndPreservesBothSwitches() throws {
        let saved = try layer()
        let cap = ControlPresentation(.key(11), layer: saved, pair: try XCTUnwrap(KeyPair(11, 12)))
        XCTAssertEqual(cap.legends.count, 1)
        XCTAssertEqual(cap.name, "Talk left · Talk right")
        XCTAssertEqual(cap.accessibilityValue(pressed: false), cap.name)
        XCTAssertEqual(saved.key(for: "SA_6"), 11)
        XCTAssertEqual(saved.key(for: "SA_7"), 12)
        XCTAssertEqual(ControlPresentation(.key(1), layer: saved, pair: KeyPair(1, 2)).legends.count, 2)
    }
}
