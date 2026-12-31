import XCTest
@testable import TypstEdit

final class BinaryHexTests: XCTestCase {
    func testFormatAndRows() {
        let data = Data([0x00, 0x41, 0x7F, 0xFF])
        XCTAssertEqual(BinaryHex.format(data), "00 41 7F FF")
        let rows = BinaryHex.rows(data, bytesPerRow: 2)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].offset, "00000000")
        XCTAssertEqual(rows[0].hex, "00 41")
        XCTAssertEqual(rows[0].ascii, ".A")
        XCTAssertEqual(rows[1].offset, "00000002")
        XCTAssertEqual(rows[1].ascii, "..")
    }

    func testParseSeparatedAndContiguousHex() throws {
        XCTAssertEqual(try BinaryHex.parse("50 4B 03 04"), Data([0x50, 0x4B, 0x03, 0x04]))
        XCTAssertEqual(try BinaryHex.parse("504B0304"), Data([0x50, 0x4B, 0x03, 0x04]))
        XCTAssertEqual(try BinaryHex.parse("0x50, 0x4B"), Data([0x50, 0x4B]))
        XCTAssertEqual(try BinaryHex.parse(""), Data())
    }

    func testParseRejectsInvalidBytes() {
        XCTAssertThrowsError(try BinaryHex.parse("50 GG"))
        XCTAssertThrowsError(try BinaryHex.parse("ABC"))
    }

    func testUnknownTextAndBinaryDetection() {
        XCTAssertTrue(TextFileEncoding.looksLikeText(Data("hello\nworld".utf8)))
        XCTAssertTrue(TextFileEncoding.looksLikeText(Data()))
        XCTAssertFalse(TextFileEncoding.looksLikeText(Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x01, 0x02])))
        XCTAssertFalse(TextFileEncoding.looksLikeText(Data([0xFF, 0x00, 0xFE, 0x01, 0x02, 0x03])))
        // UTF-32 / binary header collision (FF FE 00 00) and high-byte NUL-free blobs must stay binary.
        XCTAssertFalse(TextFileEncoding.looksLikeText(Data([0xFF, 0xFE, 0x00, 0x00, 0x89, 0x50, 0x4E, 0x47])))
        XCTAssertFalse(TextFileEncoding.looksLikeText(Data([0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE, 0xBA, 0xBE])))
        XCTAssertTrue(EditorFileTypes.isKnownBinaryFile(URL(fileURLWithPath: "/tmp/empty.wasm")))
        XCTAssertFalse(EditorFileTypes.isKnownBinaryFile(URL(fileURLWithPath: "/tmp/main.typ")))
    }

    func testBOMLessUTF16IsText() {
        let data = "A reasonably long text document\nsecond line"
            .data(using: .utf16LittleEndian)!
        XCTAssertTrue(TextFileEncoding.looksLikeText(data))
        XCTAssertEqual(TextFileEncoding.decode(data).text, "A reasonably long text document\nsecond line")
    }

    @MainActor
    func testUnappliedHexDraftMarksDirtyAndFlushesOnSave() throws {
        let controller = EditorController()
        let url = URL(fileURLWithPath: "/tmp/sample.bin")
        controller.loadBinaryDocument(url: url, data: Data([0x01, 0x02]))
        XCTAssertFalse(controller.hasUnsavedChanges)

        // User edits the hex field without clicking Apply first:
        controller.binaryHexText = "01 02 FF"
        XCTAssertTrue(controller.hasUnsavedChanges)

        let prepared = try controller.prepareBinaryDataForSave()
        XCTAssertEqual(prepared, Data([0x01, 0x02, 0xFF]))
        controller.syncSavedBinaryContent(prepared)
        XCTAssertFalse(controller.hasUnsavedChanges)
    }

    func testBinaryBytesRoundTripWithoutTextConversion() throws {
        let original = Data([0x00, 0xFF, 0x80, 0x41, 0x0A])
        let edited = try BinaryHex.parse(BinaryHex.format(original))
        XCTAssertEqual(edited, original)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("typstedit-binary-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try edited.write(to: url, options: .atomic)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testStreamReadInPlacePatchAndResize() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("typstedit-stream-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }

        let initial = Data((0..<256).map { UInt8($0) })
        try initial.write(to: url, options: .atomic)
        XCTAssertEqual(try BinaryFileStream.fileSize(at: url), 256)

        // Read a middle slice and verify baseOffset row formatting
        let slice = try BinaryFileStream.readChunk(from: url, offset: 64, length: 16)
        XCTAssertEqual(slice.count, 16)
        XCTAssertEqual(slice.first, 64)
        let rows = BinaryHex.rows(slice, baseOffset: 64)
        XCTAssertEqual(rows.first?.offset, "00000040")

        // In-place same-length patch at offset 64
        let patched = Data(repeating: 0xAA, count: 16)
        try BinaryFileStream.writeChunk(to: url, offset: 64, data: patched, originalLength: 16)
        let afterPatch = try Data(contentsOf: url)
        XCTAssertEqual(afterPatch.count, 256)
        XCTAssertEqual(afterPatch[63], 63)
        XCTAssertEqual(afterPatch[64..<80], patched)
        XCTAssertEqual(afterPatch[80], 80)

        // Size-changing streamed rewrite (16 bytes -> 4 bytes)
        let shrunk = Data([0xDE, 0xAD, 0xBE, 0xEF])
        try BinaryFileStream.writeChunk(to: url, offset: 64, data: shrunk, originalLength: 16)
        let afterShrink = try Data(contentsOf: url)
        XCTAssertEqual(afterShrink.count, 244)
        XCTAssertEqual(afterShrink[63], 63)
        XCTAssertEqual(afterShrink[64..<68], shrunk)
        XCTAssertEqual(afterShrink[68], 80)
    }
}
