import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class SavedLightingTests: XCTestCase {
    func testReadsTheSavedZonesAndRetainsColorAndBrightness() throws {
        let lighting = try read("""
            {"backlight":{"effect":"rainbow","brightness":0.83,"speed":0.47,"magic":1,"color":6721535},
             "underglow":{"effect":"solid","brightness":1,"speed":0,"magic":0.35,"color":4355327}}
            """)
        let backlight = try effect(lighting.backlight)
        XCTAssertEqual(backlight.mode, .rainbow)
        XCTAssertEqual(backlight.brightness, 0.83)
        XCTAssertEqual(backlight.color, 6_721_535)
        XCTAssertEqual(backlight.speed, 0.47)
        XCTAssertEqual(backlight.magic, 1)

        let underglow = try effect(lighting.underglow)
        XCTAssertEqual(underglow.mode, .solid)
        XCTAssertEqual(underglow.brightness, 1)
        XCTAssertEqual(underglow.color, 4_355_327)
        XCTAssertEqual(underglow.speed, 0)
        XCTAssertEqual(underglow.magic, 0.35)
    }

    func testOffDoesNotUseItsSavedColorOrBrightness() throws {
        let lighting = try read("""
            {"backlight":{"effect":"off","brightness":0.45,"color":16732120},
             "underglow":{"effect":"breath","brightness":0.82,"color":16711878}}
            """)
        XCTAssertEqual(lighting.backlight, .off)
        let underglow = try effect(lighting.underglow)
        XCTAssertEqual(underglow.mode, .breath)
        XCTAssertEqual(underglow.color, 0xff00c6)
        XCTAssertEqual(underglow.brightness, 0.82)
        XCTAssertNil(underglow.speed)
        XCTAssertNil(underglow.magic)
    }

    func testMissingLightingCannotUseTheLayerColorOrUnrecognizedPerKeyMetadata() throws {
        for field in [nil, "null", "false", """
            {"keys":[{"effect":"solid","color":16711680,"brightness":1}],"ambient":{"effect":"off"}}
            """] as [String?] {
            let lighting = try read(field)
            XCTAssertEqual(lighting.backlight, .unknown)
            XCTAssertEqual(lighting.underglow, .unknown)
        }
    }

    func testAnInvalidZoneKeepsTheOtherZoneAndLeavesUnrecognizedFieldsInert() throws {
        let invalidZones = [
            "null", "[]", #"{"effect":"solid","color":1}"#,
            #"{"effect":"twinkle","color":1,"brightness":1}"#,
            ##"{"effect":"solid","color":"#00ff00","brightness":1}"##,
            #"{"effect":"solid","color":16777216,"brightness":1}"#,
            #"{"effect":"solid","color":-1,"brightness":1}"#,
            #"{"effect":"solid","color":true,"brightness":1}"#,
            #"{"effect":"solid","color":1,"brightness":-0.1}"#,
            #"{"effect":"solid","color":1,"brightness":1.1}"#,
            #"{"effect":"solid","color":1,"brightness":true}"#,
        ]
        for invalid in invalidZones {
            let lighting = try read("""
                {"backlight":\(invalid),
                 "underglow":{"effect":"gradient","brightness":0,"color":16777215,"speed":2,"magic":"invalid"}}
                """)
            XCTAssertEqual(lighting.backlight, .unknown, invalid)
            let underglow = try effect(lighting.underglow)
            XCTAssertEqual(underglow.mode, .gradient)
            XCTAssertEqual(underglow.brightness, 0)
            XCTAssertEqual(underglow.color, 0xffffff)
            XCTAssertNil(underglow.speed)
            XCTAssertNil(underglow.magic)
        }
    }

    private func effect(_ zone: PadLightingZone) throws -> PadLightingEffect {
        let configured: PadLightingEffect?
        if case .effect(let value) = zone { configured = value } else { configured = nil }
        return try XCTUnwrap(configured)
    }

    private func read(_ lights: String?) throws -> PadSavedLighting {
        let field = lights.map { ",\"lights\":\($0)" } ?? ""
        let keymap = Data("""
            {"profiles":[{"layers":[{"name":"Example","color":16711680\(field),"layout":{
                "keymap":[["A","B"],["A","B","C","D"],["A","B","C","D"],["A","B","C"]]
            }}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: keymap, actions: Fixture.actions)
        return try XCTUnwrap(layout[Fixture.first]).lighting
    }
}
