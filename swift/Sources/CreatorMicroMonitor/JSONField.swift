/// Includes unknown fields when checking the exact shape of a JSON object.
struct JSONField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }

    /// Codable exposes each object field once. Count separators outside
    /// strings after decoding to catch unknown or duplicate fields.
    static func count(inValidated json: String) -> Int {
        var count = 0
        var inString = false
        var escaped = false
        for byte in json.utf8 {
            if escaped {
                escaped = false
            } else if inString && byte == 0x5c {
                escaped = true
            } else if byte == 0x22 {
                inString.toggle()
            } else if !inString && byte == 0x3a {
                count += 1
            }
        }
        return count
    }
}
