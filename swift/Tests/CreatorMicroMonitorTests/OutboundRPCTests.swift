import XCTest
@testable import CreatorMicroMonitor

final class OutboundRPCTests: XCTestCase {
    func testReportLimitsCountUTF8BytesAndBothDelimiters() throws {
        for (limit, count, tail) in [(1, 24, "a"), (8, 237, "ab")] {
            let text = String(repeating: "é", count: count)
            let body = #"{"x":"\#(text)\#(tail)"}"#
            let reports = try XCTUnwrap(OutboundRPC.reports(for: body.utf8, maximumReports: limit))
            XCTAssertEqual(reports.count, limit)
            XCTAssertTrue(reports.allSatisfy { $0.count == 64 && $0.prefix(3) == [6, 2, 61] })
            XCTAssertEqual(reports.flatMap { $0.dropFirst(3) }, Array(("\r\n" + body + "\r\n").utf8))

            let tooLong = #"{"x":"\#(text)\#(tail)b"}"#
            XCTAssertNil(OutboundRPC.reports(for: tooLong.utf8, maximumReports: limit))
        }
    }

    func testDelimiterCanSpanReports() throws {
        let text = String(repeating: "a", count: 50)
        let body = #"{"x":"\#(text)"}"#
        let reports = try XCTUnwrap(OutboundRPC.reports(for: body.utf8, maximumReports: 2))
        let first: [UInt8] = [6, 2, 61, 13, 10] + body.utf8 + [13]
        let second: [UInt8] = [6, 2, 1, 10] + Array(repeating: 0, count: 60)
        XCTAssertEqual(reports, [first, second])
    }
}
