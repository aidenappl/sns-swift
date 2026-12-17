import Foundation

/// UUIDv7 (RFC 9562): a 48-bit Unix millisecond timestamp, then random
/// bits, so ids sort by creation time. SNS wants v7 ids for sessions and
/// events (they dedupe retries).
enum UUIDv7 {
    static func make(at date: Date) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for idx in 6..<16 {
            bytes[idx] = UInt8.random(in: 0...255)
        }
        let millis = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        for idx in 0..<6 {
            bytes[idx] = UInt8(truncatingIfNeeded: millis >> (8 * (5 - idx)))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x70 // version 7
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 9562 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// A lowercase UUIDv7 string.
    static func string(at date: Date) -> String { make(at: date).uuidString.lowercased() }
}

/// Reads the `sub` claim of an identity token (an ES256 JWT from the app's
/// backend). The SDK doesn't verify it (SNS does); it only needs the
/// external id to send beside it. The token is never logged.
enum IdentityToken {
    static func subject(of token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = claims["sub"] as? String, !sub.isEmpty else {
            return nil
        }
        return sub
    }
}
