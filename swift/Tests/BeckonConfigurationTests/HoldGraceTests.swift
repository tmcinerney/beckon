import Foundation
import XCTest
@testable import BeckonConfiguration

final class HoldGraceTests: XCTestCase {
    // Rust producer shape: src/device.rs::hold_grace_ms_round_trips_and_absent_serialization_is_unchanged.
    private func fixture(_ field: String = "", mode: String = "hold") -> Data {
        Data("{\"kind\":\"chord\",\"keys\":[\"ctrl\",\"opt\",\"d\"],\"mode\":\"\(mode)\",\"tap_ms\":null\(field)}".utf8)
    }
    private func decode(_ data: Data) throws -> ActionDefinition {
        try JSONDecoder().decode(ActionDefinition.self, from: data)
    }
    private func object(_ action: ActionDefinition) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(action)) as? [String: Any])
    }

    func testPresentGraceRoundTripsAtBoundsAndInterior() throws {
        for grace: UInt64 in [51, 136, 250] {
            let input = fixture(",\"hold_grace_ms\":\(grace)")
            let action = try decode(input)
            XCTAssertEqual(action.hold_grace_ms, grace)
            XCTAssertEqual(action.keys, ["ctrl", "opt", "d"])
            XCTAssertEqual(action.mode, "hold")
            XCTAssertNil(action.tap_ms)
            XCTAssertEqual(try object(action) as NSDictionary,
                           try JSONSerialization.jsonObject(with: input) as? NSDictionary)
            XCTAssertEqual(try decode(JSONEncoder().encode(action)), action)
        }
    }

    func testAbsentAndNullGraceCanonicalizeToOmission() throws {
        for mode in ["hold", "toggle", "tap-hold"] {
            for field in ["", ",\"hold_grace_ms\":null"] {
                let action = try decode(fixture(field, mode: mode))
                XCTAssertNil(action.hold_grace_ms)
                let encoded = try object(action)
                XCTAssertNil(encoded["hold_grace_ms"])
                XCTAssertTrue(encoded["tap_ms"] is NSNull)
                XCTAssertEqual(try decode(JSONEncoder().encode(action)), action)
            }
        }
        // Existing three-argument construction remains source compatible.
        let legacy = ActionDefinition.chord(keys: ["d"], mode: "tap-hold", tapMilliseconds: 300)
        XCTAssertNil(legacy.hold_grace_ms)
        XCTAssertEqual(try decode(JSONEncoder().encode(legacy)), legacy)
        XCTAssertEqual(try object(legacy)["tap_ms"] as? Int, 300)
    }

    func testInvalidGraceIsRejectedRatherThanDiscarded() {
        for value in ["0", "50", "251", "-1", "18446744073709551615", "18446744073709551616",
                      "250.5", "\"250\"", "true", "[]", "{}"] {
            XCTAssertThrowsError(try decode(fixture(",\"hold_grace_ms\":\(value)")), value)
        }
        for mode in ["toggle", "tap-hold", "unknown"] {
            XCTAssertThrowsError(try decode(fixture(",\"hold_grace_ms\":250", mode: mode)), mode)
        }
        for value in ["250", "null"] {
            let json = "{\"kind\":\"tap-hold-chords\",\"tap_keys\":[\"enter\"],\"hold_keys\":[\"shift\",\"enter\"],\"hold_ms\":300,\"hold_grace_ms\":\(value)}"
            XCTAssertThrowsError(try decode(Data(json.utf8)), value)
        }
    }

    func testInvalidProgrammaticGraceCannotBeEncoded() {
        for grace: UInt64 in [0, 50, 251, UInt64.max] {
            XCTAssertThrowsError(try JSONEncoder().encode(ActionDefinition.chord(
                keys: ["d"], mode: "hold", tapMilliseconds: nil, holdGraceMilliseconds: grace)))
        }
        for mode in ["toggle", "tap-hold"] {
            XCTAssertThrowsError(try JSONEncoder().encode(ActionDefinition.chord(
                keys: ["d"], mode: mode, tapMilliseconds: 300, holdGraceMilliseconds: 250)))
        }
    }

    func testGraceSurvivesFullConfigurationRoundTrip() throws {
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(configJSON.utf8)) as? [String: Any])
        var devices = try XCTUnwrap(raw["devices"] as? [[String: Any]])
        var definition = try XCTUnwrap(devices[0]["definition"] as? [String: Any])
        definition["actions"] = ["dictate": try JSONSerialization.jsonObject(with: fixture(",\"hold_grace_ms\":250"))]
        devices[0]["definition"] = definition; raw["devices"] = devices
        let model = try JSONDecoder().decode(Configuration.self, from: JSONSerialization.data(withJSONObject: raw))
        try model.validate()
        let restored = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(restored, model)
        XCTAssertEqual(restored.devices[0].definition.actions["dictate"]?.hold_grace_ms, 250)
    }
}
