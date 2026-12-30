import XCTest

final class PadFirmwareTests: XCTestCase {
    private func packet(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return [6, 2, UInt8(bytes.count)] + bytes + Array(repeating: 0, count: 61 - bytes.count)
    }

    func testIndependentDecoderRejectsMalformedWritesAndDuplicateRequests() throws {
        var pad = PadFirmware(layer: 4)
        let status = packet("\r\n{\"id\":1,\"method\":\"device.status\"}\r\n")
        for index in [0, 1, 2, 63] {
            var corrupt = status
            corrupt[index] = 255
            XCTAssertThrowsError(try pad.write(corrupt))
        }
        XCTAssertThrowsError(try pad.write(Array(status.dropLast())))
        XCTAssertThrowsError(try pad.write(packet(#"{"id":1,"method":"device.status"}"#)))
        pad.disconnect()
        XCTAssertTrue(try XCTUnwrap(pad.write(status).first).contains(#""layer_index":4"#))
        XCTAssertThrowsError(try pad.write(status))
        XCTAssertEqual(pad.commands, [.status])
    }

    func testCannotPassByAcknowledgingTheRequestWithoutModellingItsEffect() throws {
        var pad = PadFirmware(layer: 2)
        let header = "\r\n" + #"{"method":"kb.sa.rgb","params":"#
        let red = #"{"sa":[23,24],"c":16711680,"b":0.25,"e":1}"#
        func send(_ parameters: String, id: Int) throws -> [String] {
            XCTAssertTrue(try pad.write(packet(header)).isEmpty)
            return try pad.write(packet(parameters + ",\"id\":\(id)}\r\n"))
        }
        pad.nextFault = .refuse
        XCTAssertTrue(try XCTUnwrap(send(red, id: 10).first).contains("error"))
        XCTAssertTrue(pad.lights.isEmpty)
        pad.nextFault = .loseReply
        XCTAssertTrue(try send(red, id: 11).isEmpty)
        let expected = PadFirmware.Light(color: 0xff0000, brightness: 0.25)
        XCTAssertEqual(pad.lights, [23: expected, 24: expected])
        XCTAssertThrowsError(try send(#"{"sa":[23,24],"e":0,"b":0}"#, id: 12))
        XCTAssertThrowsError(try send(#"{"sa":[23,23],"e":0}"#, id: 13))
        XCTAssertThrowsError(try send(#"{"sa":[true],"e":0}"#, id: 16))
        XCTAssertThrowsError(try send(#"{"sa":[23],"e":false}"#, id: 17))
        XCTAssertThrowsError(try send(#"{"sa":[24],"e":1,"b":true,"c":7}"#, id: 18))
        XCTAssertEqual(pad.lights, [23: expected, 24: expected])
        _ = try send(#"{"sa":[23],"e":0}"#, id: 14)
        XCTAssertEqual(pad.lights, [24: expected])
        _ = try send(#"{"sa":[24],"e":0}"#, id: 15)
        XCTAssertTrue(pad.lights.isEmpty)
    }

    func testDisconnectDropsFragmentsAndSelectorCannotWriteProfileOrUnknownMethods() throws {
        var pad = PadFirmware(layer: 4)
        _ = try pad.write(packet("\r\n{\"id\":1,"))
        XCTAssertTrue(pad.incomplete)
        pad.disconnect()
        XCTAssertFalse(pad.incomplete)
        for (index, method) in [
            #""method":"kb.pl.set","params":{"l":false}"#,
            #""method":"kb.pl.set","params":{"l":true}"#,
            #""method":"kb.pl.set","params":{"l":0}"#,
            #""method":"kb.pl.set","params":{"l":6}"#,
            #""method":"kb.pl.set","params":{"p":0,"l":1}"#,
            #""method":"fs.put","params":{}"#,
        ].enumerated() {
            let request = packet("\r\n{\"id\":\(index + 1),\(method)}\r\n")
            XCTAssertThrowsError(try pad.write(request))
        }
        XCTAssertEqual(pad.layer, 4)
        XCTAssertTrue(pad.commands.isEmpty)
    }
}
