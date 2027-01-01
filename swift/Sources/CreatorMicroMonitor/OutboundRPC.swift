/// Frames a JSON command within the caller's report limit, counting both CRLF delimiters.
enum OutboundRPC {
    static func reports(for body: some Collection<UInt8>, maximumReports: Int) -> [[UInt8]]? {
        let delimiter: [UInt8] = [13, 10]
        let byteCount = body.count + 2 * delimiter.count
        let reportCount = (byteCount + Report.maxPayload - 1) / Report.maxPayload
        guard reportCount <= maximumReports else { return nil }

        var payload = delimiter
        payload.append(contentsOf: body)
        payload.append(contentsOf: delimiter)
        return stride(from: 0, to: payload.count, by: Report.maxPayload).map { offset in
            let chunk = payload[offset ..< min(offset + Report.maxPayload, payload.count)]
            var report = [Report.id, Report.Channel.rpc.rawValue, UInt8(chunk.count)]
            report.append(contentsOf: chunk)
            report.append(contentsOf: repeatElement(0, count: Report.size - report.count))
            return report
        }
    }
}
