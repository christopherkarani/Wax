import Foundation

package extension Data {
    /// Lowercased hex string encoding.
    var hexString: String {
        var out = String()
        out.reserveCapacity(count * 2)
        for byte in self {
            let hi = Int(byte >> 4)
            let lo = Int(byte & 0x0F)
            out.append(Self.hexTable[hi])
            out.append(Self.hexTable[lo])
        }
        return out
    }

    /// Decodes what ``hexString`` writes, in either case. `nil` for anything else.
    init?(hexString: String) {
        let digits = Array(hexString.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Self.nibble(digits[index]), let low = Self.nibble(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        self = bytes
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private static let hexTable: [Character] = Array("0123456789abcdef")
}

