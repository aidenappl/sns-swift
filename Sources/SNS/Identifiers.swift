import Foundation

/// UUIDv7 (RFC 9562): a 48-bit Unix millisecond timestamp, then random
/// bits, so ids sort by creation time. SNS wants v7 ids for sessions and
/// events (they dedupe retries).
///
/// Ids made in the same millisecond in one process still sort in the order
/// they were made: the 12-bit `rand_a` field is a counter that starts at a
/// random value in each millisecond and counts up (RFC 9562 method 3). The
/// event queue's file names rely on it to keep events in order.
enum UUIDv7 {
    private static let sequence = Locked<(millis: UInt64, counter: UInt16)>((0, 0))

    static func make(at date: Date) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for idx in 8..<16 {
            bytes[idx] = UInt8.random(in: 0...255)
        }
        let (millis, counter) = sequence.update { state in
            let now = UInt64(max(0, date.timeIntervalSince1970 * 1000))
            if now <= state.millis, state.millis - now <= 10 {
                // The same millisecond (or one the counter already ran
                // past): count up, carrying into the timestamp when the
                // counter is full (RFC 9562 6.2).
                if state.counter < 0xFFF {
                    state.counter += 1
                } else {
                    state = (state.millis + 1, 0)
                }
            } else {
                // A new millisecond: a random start with room to count up.
                state = (now, UInt16.random(in: 0..<0x800))
            }
            return state
        }
        for idx in 0..<6 {
            bytes[idx] = UInt8(truncatingIfNeeded: millis >> (8 * (5 - idx)))
        }
        bytes[6] = UInt8(counter >> 8)
        bytes[7] = UInt8(truncatingIfNeeded: counter)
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

/// The device's locale as a BCP 47 tag ("en-US", "zh-Hans-CN"), what
/// `DeviceInfo.locale` carries.
enum LocaleTag {
    static func current() -> String {
        if #available(iOS 16, macOS 13, *) {
            return Locale.current.identifier(.bcp47)
        }
        return fromLegacy(Locale.current.identifier)
    }

    /// iOS 15 has no `identifier(.bcp47)`: its identifier is ICU's
    /// ("en_US", "en_US@calendar=japanese"). Keywords are dropped and
    /// underscores become hyphens, which gives iOS 16's tag for a language
    /// and region (iOS 16 also drops a script that is the region's default,
    /// "zh-Hans-CN" becoming "zh-CN"; this keeps it).
    static func fromLegacy(_ identifier: String) -> String {
        let base = identifier.split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        return base.replacingOccurrences(of: "_", with: "-")
    }
}
