import Foundation

/// Formatting and parsing for the binary editor's editable hex representation.
/// Bytes are written as two hexadecimal digits, separated by spaces. A single
/// contiguous hex string and an optional `0x` prefix are accepted as well.
enum BinaryHex {
    struct Row: Equatable, Sendable {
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

    static func rows(_ data: Data, baseOffset: UInt64 = 0, bytesPerRow: Int = 16) -> [Row] {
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
            let absoluteOffset = baseOffset + UInt64(offset)
            let offsetFormat = absoluteOffset > 0xFFFF_FFFF ? "%012llX" : "%08llX"
            result.append(Row(
                offset: String(format: offsetFormat, absoluteOffset),
                hex: hex,
                ascii: ascii
            ))
            offset = end
        }
        return result
    }
}

/// Random-access streaming reader/writer for arbitrarily large binary files.
/// Keeps memory usage bounded to a single window (64 KB) for viewing/editing
/// and 1 MB buffers when a size-changing save rewrites the file.
enum BinaryFileStream {
    /// Default window size loaded into the binary editor at once (64 KB = 4,096 rows).
    static let pageSize: Int = 64 * 1024
    private static let streamCopyChunkSize: Int = 1024 * 1024

    static func fileSize(at url: URL) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    static func readChunk(from url: URL, offset: UInt64, length: Int = pageSize) throws -> Data {
        guard length > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: length) ?? Data()
    }

    /// Writes `data` at `offset`, replacing `originalLength` bytes.
    /// - When `data.count == originalLength`, patches the file in place without
    ///   copying or loading the rest of the file.
    /// - When the length changes, streams the untouched prefix/suffix in 1 MB
    ///   chunks into a temporary file and atomically replaces `url`.
    static func writeChunk(
        to url: URL,
        offset: UInt64,
        data: Data,
        originalLength: Int
    ) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
            return
        }

        if data.count == originalLength {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            return
        }

        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".typstedit-bin-\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: tempURL)
            defer { try? writer.close() }

            // 1. Stream prefix [0 ..< offset]
            var remainingPrefix = offset
            while remainingPrefix > 0 {
                let toRead = Int(min(UInt64(streamCopyChunkSize), remainingPrefix))
                guard let chunk = try reader.read(upToCount: toRead), !chunk.isEmpty else { break }
                try writer.write(contentsOf: chunk)
                remainingPrefix -= UInt64(chunk.count)
            }

            // 2. Write replacement chunk
            if !data.isEmpty {
                try writer.write(contentsOf: data)
            }

            // 3. Stream suffix [offset + originalLength ..< EOF]
            try reader.seek(toOffset: offset + UInt64(max(0, originalLength)))
            while let chunk = try reader.read(upToCount: streamCopyChunkSize), !chunk.isEmpty {
                try writer.write(contentsOf: chunk)
            }
            try writer.synchronize()
        }

        _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
    }
}
