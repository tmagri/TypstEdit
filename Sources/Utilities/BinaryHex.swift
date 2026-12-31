import Foundation

/// Formatting and parsing for the binary editor's editable hex representation.
/// Bytes are written as two hexadecimal digits, separated by spaces. A single
/// contiguous hex string and an optional `0x` prefix are accepted as well.
enum BinaryHex {
    struct Row: Equatable {
        let offset: String
        let hex: String
        let ascii: String
    }

    enum ParseError: Error, LocalizedError {
        case invalidToken(String)

        var errorDescription: String? {
            switch self {
            case .invalidToken(let token):
                return "“\(token)” is not a byte. Use two hexadecimal digits, separated by spaces."
            }
        }
    }

    static func format(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func parse(_ text: String) throws -> Data {
        let cleaned = text.replacingOccurrences(of: ",", with: " ")
        let tokens = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return Data() }

        // Also accept a contiguous string such as "504B0304".
        if tokens.count == 1 {
            var token = tokens[0]
            if token.lowercased().hasPrefix("0x") {
                token = String(token.dropFirst(2))
            }
            if token.count > 2 {
                guard token.count % 2 == 0 else {
                    throw ParseError.invalidToken(tokens[0])
                }
                var bytes: [UInt8] = []
                var index = token.startIndex
                while index < token.endIndex {
                    let next = token.index(index, offsetBy: 2)
                    guard let byte = UInt8(token[index..<next], radix: 16) else {
                        throw ParseError.invalidToken(tokens[0])
                    }
                    bytes.append(byte)
                    index = next
                }
                return Data(bytes)
            }
        }

        var bytes: [UInt8] = []
        for token in tokens {
            var value = token
            if value.lowercased().hasPrefix("0x") {
                value = String(value.dropFirst(2))
            }
            guard value.count == 2, let byte = UInt8(value, radix: 16) else {
                throw ParseError.invalidToken(token)
            }
            bytes.append(byte)
        }
        return Data(bytes)
    }

    static func rows(_ data: Data, bytesPerRow: Int = 16) -> [Row] {
        let width = max(1, bytesPerRow)
        var result: [Row] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + width, data.count)
            let slice = data[offset..<end]
            let hex = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ascii = slice.map { byte in
                (32...126).contains(byte) ? String(UnicodeScalar(byte)) : "."
            }.joined()
            result.append(Row(
                offset: String(format: "%08X", offset),
                hex: hex,
                ascii: ascii
            ))
            offset = end
        }
        return result
    }
}
